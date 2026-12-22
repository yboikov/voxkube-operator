#!/usr/bin/env bash
# Runs the repeatable 16-stage VoxKube E2E test suite against a k3s cluster
# with an external Docker openvox-agent container and a self-contained Git HTTP+SSH server.
set -euo pipefail

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

NAMESPACE="${NAMESPACE:-openvox}"
INFRA_NS="${INFRA_NS:-e2e-infra}"
CLUSTER="${CLUSTER:-e2e}"
AGENT_CONTAINER="voxkube-e2e-agent-ext"
SURVIVE_CONTAINER="voxkube-e2e-agent-survive"
AGENT_CERTNAME="web01.e2e.local"
VPS_IP="${VPS_IP:-$(hostname -I | awk '{print $1}')}"

PASS=0
FAIL=0
FAILURES=()

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
pass() { PASS=$((PASS + 1)); printf '\033[0;32m  [PASS] %s\033[0m\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); FAILURES+=("$*"); printf '\033[0;31m  [FAIL] %s\033[0m\n' "$*" >&2; }

assert_eq() {
  local label="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then
    pass "${label} (=${got})"
  else
    fail "${label}: got '${got}', want '${want}'"
  fi
}

assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  # Use a here-string rather than a pipe so grep -qF exiting early on >64 KiB
  # payloads (e.g. node_exporter /metrics) never triggers SIGPIPE under pipefail.
  if grep -qF -- "$needle" <<< "$haystack"; then
    pass "${label}"
  else
    fail "${label}: expected to contain '${needle}', got: $(printf '%s' "$haystack" | head -c 400)"
  fi
}

assert_not_contains() {
  local label="$1" haystack="$2" needle="$3"
  if ! grep -qF -- "$needle" <<< "$haystack"; then
    pass "${label}"
  else
    fail "${label}: expected NOT to contain '${needle}'"
  fi
}

wait_for() {
  local desc="$1" timeout="$2" cmd="$3"
  local start
  start=$(date +%s)
  while true; do
    if eval "$cmd" >/dev/null 2>&1; then
      return 0
    fi
    if [ $(( $(date +%s) - start )) -ge "$timeout" ]; then
      fail "Timed out after ${timeout}s waiting for: ${desc}"
      return 1
    fi
    sleep 3
  done
}

cleanup_before_run() {
  log "Cleaning up any previous E2E run state (idempotent reset)"
  docker rm -f "${AGENT_CONTAINER}" "${SURVIVE_CONTAINER}" >/dev/null 2>&1 || true
  # Delete VoxCluster FIRST so autoCreateVoxNode cannot recreate VoxNodes during teardown
  kubectl -n "${NAMESPACE}" delete voxdiscovery --all --ignore-not-found --timeout=30s >/dev/null 2>&1 || true
  kubectl -n "${NAMESPACE}" delete voxcluster "${CLUSTER}" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  for vn in $(kubectl -n "${NAMESPACE}" get voxnode -o name 2>/dev/null || true); do
    kubectl -n "${NAMESPACE}" annotate "${vn}" voxkube.io/skip-cleanup=true --overwrite >/dev/null 2>&1 || true
  done
  kubectl -n "${NAMESPACE}" delete voxnode --all --ignore-not-found --timeout=30s >/dev/null 2>&1 || true
  # Clean retained CA PVC + Secret + test secrets so every E2E run starts fresh
  kubectl -n "${NAMESPACE}" delete pvc "${CLUSTER}-ca-data" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "${NAMESPACE}" delete secret "${CLUSTER}-ca-tls" e2e-role-secret e2e-git-https e2e-git-ssh e2e-autosign-psk --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete namespace "${INFRA_NS}" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
  wait_for "old cluster pods removed" 60 "[ -z \"\$(kubectl -n ${NAMESPACE} get pods -l app.kubernetes.io/instance=${CLUSTER} -o name 2>/dev/null)\" ]" || true
}

# ==============================================================================
# Start E2E Suite
# ==============================================================================
cleanup_before_run

log "1. Deploying self-contained Git HTTP+SSH server in ${INFRA_NS}"
kubectl create namespace "${INFRA_NS}"
SSH_TMP=$(mktemp -d)
ssh-keygen -t ed25519 -N "" -f "${SSH_TMP}/id_ed25519" -C "e2e@voxkube" >/dev/null
kubectl -n "${INFRA_NS}" create secret generic git-authorized-keys --from-file=authorized_keys="${SSH_TMP}/id_ed25519.pub"
kubectl -n "${NAMESPACE}" create secret generic e2e-git-ssh --from-file=ssh-privatekey="${SSH_TMP}/id_ed25519"
kubectl -n "${NAMESPACE}" create secret generic e2e-git-https --from-literal=username=gituser --from-literal=token=e2e-token-123
rm -rf "${SSH_TMP}"

kubectl -n "${INFRA_NS}" apply -f - <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: git-server
spec:
  replicas: 1
  selector:
    matchLabels: { app: git-server }
  template:
    metadata:
      labels: { app: git-server }
    spec:
      containers:
        - name: git-server
          image: voxkube-e2e-git:latest
          imagePullPolicy: Never
          ports:
            - { name: http, containerPort: 8080 }
            - { name: ssh, containerPort: 2222 }
          volumeMounts:
            - { name: auth, mountPath: /auth, readOnly: true }
      volumes:
        - name: auth
          secret: { secretName: git-authorized-keys }
---
apiVersion: v1
kind: Service
metadata:
  name: git-server
spec:
  selector: { app: git-server }
  ports:
    - { name: http, port: 8080, targetPort: 8080 }
    - { name: ssh, port: 2222, targetPort: 2222 }
EOF
kubectl -n "${INFRA_NS}" rollout status deployment/git-server --timeout=90s
pass "Self-contained Git HTTP+SSH server running"

log "2. Deploying VoxCluster '${CLUSTER}' (PSS restricted + random OpenShift-like UID 1000720000 + NodePort)"
SERVER_IMAGE_YAML=""
if [ -n "${SERVER_IMAGE:-}" ]; then
  SERVER_IMAGE_YAML="    image: ${SERVER_IMAGE}"
fi
kubectl -n "${NAMESPACE}" apply -f - <<EOF
apiVersion: voxkube.io/v1alpha1
kind: VoxCluster
metadata:
  name: ${CLUSTER}
spec:
  code:
    mode: pvc
  ca:
    storageSize: 1Gi
    autosignMode: voxnode
    javaArgs: "-Xms256m -Xmx384m"
    resources:
      requests:
        memory: 256Mi
  server:
${SERVER_IMAGE_YAML}
    replicas: 2
    maxActiveInstances: 1
    javaArgs: "-Xms512m -Xmx512m"
    securityContext:
      runAsUser: 1000720000
      runAsGroup: 0
  database:
    enabled: true
    javaArgs: "-Xms256m -Xmx512m"
    softWriteFailure: true
    resources:
      requests:
        memory: 256Mi
    postgres:
      mode: builtin
  networking:
    server:
      externalHostname: puppet.e2e.local
      serviceType: NodePort
    ca:
      externalHostname: puppet-ca.e2e.local
      serviceType: NodePort
  hieraSecrets:
    enabled: true
EOF

echo "Waiting for VoxCluster '${CLUSTER}' to reach Phase=Running (up to 300s)..."
if wait_for "VoxCluster Phase=Running" 300 "[ \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.phase}')\" = 'Running' ]"; then
  pass "VoxCluster reached Phase=Running under PSS restricted + UID 1000720000"
fi

READY_REPS=$(kubectl -n "${NAMESPACE}" get vc "${CLUSTER}" -o jsonpath='{.status.readyReplicas}')
assert_eq "VoxCluster readyReplicas" "${READY_REPS}" "2"

SRV_EXT_URL=$(kubectl -n "${NAMESPACE}" get vc "${CLUSTER}" -o jsonpath='{.status.serverExternalURL}')
CA_EXT_URL=$(kubectl -n "${NAMESPACE}" get vc "${CLUSTER}" -o jsonpath='{.status.caExternalURL}')
assert_contains "serverExternalURL populated" "${SRV_EXT_URL}" "https://puppet.e2e.local:"
assert_contains "caExternalURL populated" "${CA_EXT_URL}" "https://puppet-ca.e2e.local:"

SRV_PORT="${SRV_EXT_URL##*:}"
CA_PORT="${CA_EXT_URL##*:}"
echo "  Server NodePort=${SRV_PORT}, CA NodePort=${CA_PORT}, VPS_IP=${VPS_IP}"

log "3. Verifying OpenVox DB hardening (port 8080 localhost-only) & PKI split (no ca.key / pp_cli_auth in compiler or DB pods)"
DB_SVC_PORTS=$(kubectl -n "${NAMESPACE}" get svc "${CLUSTER}-db" -o jsonpath='{.spec.ports[*].port}')
assert_eq "DB Service exposes only port 8081" "${DB_SVC_PORTS}" "8081"

DB_POD=$(kubectl -n "${NAMESPACE}" get pod -l "app.kubernetes.io/instance=${CLUSTER},app.kubernetes.io/component=db" -o jsonpath='{.items[0].metadata.name}')
DB_POD_IP=$(kubectl -n "${NAMESPACE}" get pod "${DB_POD}" -o jsonpath='{.status.podIP}')
if curl -fsS --max-time 3 "http://${DB_POD_IP}:8080/status/v1/simple" >/dev/null 2>&1; then
  fail "DB plain HTTP 8080 is reachable on pod IP ${DB_POD_IP} (expected localhost-only)"
else
  pass "DB plain HTTP 8080 refused on pod IP ${DB_POD_IP} (localhost-only)"
fi

# Verify NO compiler pod contains ca.key or a pp_cli_auth certificate
SRV_PODS=$(kubectl -n "${NAMESPACE}" get pod -l "app.kubernetes.io/instance=${CLUSTER},app.kubernetes.io/component=server" -o jsonpath='{.items[*].metadata.name}')
for p in ${SRV_PODS}; do
  SRV_SECRETS=$(kubectl -n "${NAMESPACE}" get pod "${p}" -o jsonpath='{.spec.volumes[*].secret.secretName}')
  assert_contains "Compiler pod ${p} mounts ${CLUSTER}-server-tls" "${SRV_SECRETS}" "${CLUSTER}-server-tls"
  assert_not_contains "Compiler pod ${p} does NOT mount ${CLUSTER}-ca-tls" "${SRV_SECRETS}" "${CLUSTER}-ca-tls"
  if kubectl -n "${NAMESPACE}" exec "${p}" -c openvox-server -- sh -c 'test ! -e /etc/puppetlabs/puppet/ssl-certs/ca.key && test -z "$(find /etc/puppetlabs/puppet/ssl-certs /var/cache/puppetlabs/ssldir -name "*ca*key*" 2>/dev/null)"'; then
    pass "Compiler pod ${p} contains no ca.key"
  else
    fail "Compiler pod ${p} unexpectedly contains ca.key!"
  fi
  SRV_CERT_TEXT=$(kubectl -n "${NAMESPACE}" exec "${p}" -c openvox-server -- openssl x509 -in /etc/puppetlabs/puppet/ssl-certs/tls.crt -noout -text)
  assert_not_contains "Compiler pod ${p} cert has no pp_cli_auth OID" "${SRV_CERT_TEXT}" "1.3.6.1.4.1.34380.1.3.39"
done

# Verify OpenVox DB pod contains no ca.key, no pp_cli_auth cert, and mounts crl.pem + certificate-allowlist
DB_SECRETS=$(kubectl -n "${NAMESPACE}" get pod "${DB_POD}" -o jsonpath='{.spec.volumes[*].secret.secretName}')
assert_contains "DB pod ${DB_POD} mounts ${CLUSTER}-db-tls" "${DB_SECRETS}" "${CLUSTER}-db-tls"
assert_not_contains "DB pod ${DB_POD} does NOT mount ${CLUSTER}-ca-tls" "${DB_SECRETS}" "${CLUSTER}-ca-tls"
if kubectl -n "${NAMESPACE}" exec "${DB_POD}" -c openvox-db -- sh -c 'test ! -e /etc/puppetlabs/puppetdb/ssl/ca.key && test -s /etc/puppetlabs/puppetdb/ssl/crl.pem && test -s /etc/puppetlabs/puppetdb/certificate-allowlist'; then
  pass "DB pod ${DB_POD} has no ca.key and mounts crl.pem + certificate-allowlist"
else
  fail "DB pod ${DB_POD} failed PKI/CRL/allowlist file check!"
fi
DB_CERT_TEXT=$(kubectl -n "${NAMESPACE}" exec "${DB_POD}" -c openvox-db -- openssl x509 -in /etc/puppetlabs/puppetdb/ssl/tls.crt -noout -text)
assert_not_contains "DB pod ${DB_POD} cert has no pp_cli_auth OID" "${DB_CERT_TEXT}" "1.3.6.1.4.1.34380.1.3.39"

# Verify v0.3.0 production workload controls (#36): probes, DB/CA javaArgs & resources, softWriteFailure, PDB, anti-affinity
CA_POD=$(kubectl -n "${NAMESPACE}" get pod -l "app.kubernetes.io/instance=${CLUSTER},app.kubernetes.io/component=ca" -o jsonpath='{.items[0].metadata.name}')
SRV_POD_FIRST=$(printf '%s\n' ${SRV_PODS} | head -n 1)
for pair in "${CA_POD}:openvox-ca" "${SRV_POD_FIRST}:openvox-server" "${DB_POD}:openvox-db"; do
  pod="${pair%%:*}"
  ctr="${pair##*:}"
  PROBES=$(kubectl -n "${NAMESPACE}" get pod "${pod}" -o jsonpath="{.spec.containers[?(@.name=='${ctr}')].startupProbe.periodSeconds},{.spec.containers[?(@.name=='${ctr}')].livenessProbe.periodSeconds}")
  assert_eq "Pod ${pod} (${ctr}) has startupProbe (10s) and livenessProbe (20s)" "${PROBES}" "10,20"
done
DB_JAVA=$(kubectl -n "${NAMESPACE}" get pod "${DB_POD}" -o jsonpath="{.spec.containers[?(@.name=='openvox-db')].env[?(@.name=='JAVA_ARGS')].value}")
DB_MEM=$(kubectl -n "${NAMESPACE}" get pod "${DB_POD}" -o jsonpath="{.spec.containers[?(@.name=='openvox-db')].resources.requests.memory}")
CA_MEM=$(kubectl -n "${NAMESPACE}" get pod "${CA_POD}" -o jsonpath="{.spec.containers[?(@.name=='openvox-ca')].resources.requests.memory}")
assert_eq "DB pod received spec.database.javaArgs" "${DB_JAVA}" "-Xms256m -Xmx512m"
assert_eq "DB pod received spec.database.resources.requests.memory" "${DB_MEM}" "256Mi"
assert_eq "CA pod received spec.ca.resources.requests.memory" "${CA_MEM}" "256Mi"

PUPPETDB_CONF=$(kubectl -n "${NAMESPACE}" get cm "${CLUSTER}-server-config" -o jsonpath='{.data.puppetdb\.conf}')
assert_contains "puppetdb.conf sets soft_write_failure = true" "${PUPPETDB_CONF}" "soft_write_failure = true"

PDB_MAX=$(kubectl -n "${NAMESPACE}" get pdb "${CLUSTER}-server" -o jsonpath='{.spec.maxUnavailable}' 2>/dev/null || true)
assert_eq "Compiler PDB ${CLUSTER}-server created with maxUnavailable=1" "${PDB_MAX}" "1"
if kubectl -n "${NAMESPACE}" get pdb "${CLUSTER}-db" >/dev/null 2>&1; then
  fail "DB PDB ${CLUSTER}-db should NOT exist when database.replicas=1"
else
  pass "DB PDB ${CLUSTER}-db omitted for single-replica OpenVox DB"
fi

SRV_AFFINITY=$(kubectl -n "${NAMESPACE}" get pod "${SRV_POD_FIRST}" -o jsonpath='{.spec.affinity.podAntiAffinity.preferredDuringSchedulingIgnoredDuringExecution[0].podAffinityTerm.topologyKey}')
assert_eq "Compilers have default soft pod anti-affinity on hostname" "${SRV_AFFINITY}" "kubernetes.io/hostname"

HIERA_SHARDS_INIT=$(kubectl -n "${NAMESPACE}" get vc "${CLUSTER}" -o jsonpath='{.status.hieraSecrets.shards}')
HIERA_CAP_REASON=$(kubectl -n "${NAMESPACE}" get vc "${CLUSTER}" -o jsonpath='{.status.conditions[?(@.type=="HieraSecretsCapacity")].reason}')
assert_eq "Initial status.hieraSecrets.shards" "${HIERA_SHARDS_INIT}" "1"
assert_eq "HieraSecretsCapacity condition reason" "${HIERA_CAP_REASON}" "WithinLimit"

# Verify OpenVox pinned package versions in server and DB images
EXPECTED_OPENVOX_VERSION="${EXPECTED_OPENVOX_VERSION:-8.19.0}"
if [ -n "${EXPECTED_OPENVOX_VERSION}" ] && [ -z "${SERVER_IMAGE:-}" ]; then
  SRV_PKGS=$(kubectl -n "${NAMESPACE}" exec "${SRV_POD_FIRST}" -c openvox-server -- cat /usr/share/voxkube/openvox-packages.txt 2>/dev/null || true)
  DB_PKGS=$(kubectl -n "${NAMESPACE}" exec "${DB_POD}" -c openvox-db -- cat /usr/share/voxkube/openvox-packages.txt 2>/dev/null || true)
  assert_contains "Server image includes openvox-server-${EXPECTED_OPENVOX_VERSION}" "${SRV_PKGS}" "openvox-server-${EXPECTED_OPENVOX_VERSION}"
  assert_contains "Server image includes openvoxdb-termini-${EXPECTED_OPENVOX_VERSION}" "${SRV_PKGS}" "openvoxdb-termini-${EXPECTED_OPENVOX_VERSION}"
  assert_contains "DB image includes openvoxdb-${EXPECTED_OPENVOX_VERSION}" "${DB_PKGS}" "openvoxdb-${EXPECTED_OPENVOX_VERSION}"
fi

log "4. Starting external Docker openvox-agent container (${AGENT_CONTAINER}) & testing CSR + pp_role + autoCreateVoxNode"
docker run -d --name "${AGENT_CONTAINER}" \
  --add-host "puppet.e2e.local:${VPS_IP}" \
  --add-host "puppet-ca.e2e.local:${VPS_IP}" \
  voxkube-e2e-agent:el9 sleep infinity >/dev/null

docker exec "${AGENT_CONTAINER}" sh -eu -c "
mkdir -p /etc/puppetlabs/puppet
cat <<'CONF' > /etc/puppetlabs/puppet/puppet.conf
[main]
certname = ${AGENT_CERTNAME}
server = puppet.e2e.local
serverport = ${SRV_PORT}
ca_server = puppet-ca.e2e.local
ca_port = ${CA_PORT}
environment = production
CONF
cat <<'CSR' > /etc/puppetlabs/puppet/csr_attributes.yaml
---
extension_requests:
  pp_role: webserver
  pp_datacenter: hel1
CSR
/opt/puppetlabs/bin/puppet ssl submit_request
"
pass "External Docker agent submitted CSR with pp_role=webserver, pp_datacenter=hel1"

# Trigger immediate VoxCluster reconcile so autoCreateVoxNode runs right away
kubectl -n "${NAMESPACE}" annotate vc "${CLUSTER}" "voxkube.io/sync-now=$(date +%s)" --overwrite >/dev/null

if wait_for "auto-created VoxNode ${AGENT_CERTNAME}" 90 "kubectl -n ${NAMESPACE} get voxnode ${AGENT_CERTNAME}"; then
  pass "Operator auto-created VoxNode ${AGENT_CERTNAME}"
fi

if wait_for "VoxNode pp_role extracted from pending CSR" 90 "[ \"\$(kubectl -n ${NAMESPACE} get vn ${AGENT_CERTNAME} -o jsonpath='{.status.certificateExtensions.pp_role}')\" = 'webserver' ]"; then
  pass "Pending CSR extension pp_role=webserver populated in VoxNode.status.certificateExtensions"
fi

VN_STATE=$(kubectl -n "${NAMESPACE}" get vn "${AGENT_CERTNAME}" -o jsonpath='{.spec.state}')
VN_ROLE=$(kubectl -n "${NAMESPACE}" get vn "${AGENT_CERTNAME}" -o jsonpath='{.status.role}')
VN_DC=$(kubectl -n "${NAMESPACE}" get vn "${AGENT_CERTNAME}" -o jsonpath='{.status.certificateExtensions.pp_datacenter}')
VN_MSG=$(kubectl -n "${NAMESPACE}" get vn "${AGENT_CERTNAME}" -o jsonpath='{.status.conditions[0].message}')
assert_eq "auto-created VoxNode spec.state" "${VN_STATE}" "PendingApproval"
assert_eq "pending VoxNode status.role" "${VN_ROLE}" "webserver"
assert_eq "pending VoxNode pp_datacenter" "${VN_DC}" "hel1"
assert_contains "PendingApproval message names pp_role" "${VN_MSG}" 'pp_role "webserver"'

log "5. Creating role-scoped Hiera Secret + approving VoxNode -> Active + running puppet agent -t"
kubectl -n "${NAMESPACE}" create secret generic e2e-role-secret --from-literal=secret_token=super-secret-e2e-value
kubectl -n "${NAMESPACE}" label secret e2e-role-secret \
  voxkube.io/hiera-secret=true \
  voxkube.io/hiera-scope=role \
  voxkube.io/hiera-role=webserver

kubectl -n "${NAMESPACE}" patch vn "${AGENT_CERTNAME}" --type=merge -p '{
  "spec": {
    "state": "Active",
    "classification": {
      "classes": ["profile::nginx"],
      "parameters": {
        "http_port": "8088",
        "welcome_message": "Hello from E2E"
      }
    }
  }
}'

if wait_for "VoxNode CSR signed" 90 "[ \"\$(kubectl -n ${NAMESPACE} get vn ${AGENT_CERTNAME} -o jsonpath='{.status.certificateSigned}')\" = 'true' ]"; then
  pass "Operator signed CSR for ${AGENT_CERTNAME}"
fi

FP=$(kubectl -n "${NAMESPACE}" get vn "${AGENT_CERTNAME}" -o jsonpath='{.status.certificateFingerprint}')
assert_contains "Real SHA256 fingerprint populated" "${FP}" ":"

ENC_YAML=$(kubectl -n "${NAMESPACE}" get cm "${CLUSTER}-enc-nodes" -o json | jq -r ".data[\"${AGENT_CERTNAME}.yaml\"] // empty")
assert_contains "ENC has pp_role fallback role: webserver" "${ENC_YAML}" "role: webserver"
assert_contains "ENC has explicit voxkube_role: webserver" "${ENC_YAML}" "voxkube_role: webserver"
assert_contains "ENC has class profile::nginx" "${ENC_YAML}" "profile::nginx"
HIERA_YAML=$(kubectl -n "${NAMESPACE}" get cm "${CLUSTER}-server-config" -o jsonpath='{.data.hiera\.yaml}')
assert_contains "hiera.yaml selects role-scoped Hiera via voxkube_role" "${HIERA_YAML}" "roles_%{voxkube_role}.yaml"

HIERA_ROLE=$(kubectl -n "${NAMESPACE}" get secret "${CLUSTER}-hiera-secrets" -o jsonpath='{.data.roles_webserver\.yaml}' | base64 -d)
assert_contains "Hiera roles_webserver.yaml has secret_token" "${HIERA_ROLE}" "secret_token: super-secret-e2e-value"
assert_contains "Hiera roles_webserver.yaml marks secret Sensitive" "${HIERA_ROLE}" "convert_to: Sensitive"

# Wait until kubelet syncs ENC ConfigMap into ALL compiler pods (kubelet syncPeriod can take up to 60s)
wait_for "ENC ConfigMap synced into compiler pods" 90 "(
  for p in \$(kubectl -n ${NAMESPACE} get pod -l app.kubernetes.io/instance=${CLUSTER},app.kubernetes.io/component=server -o name); do
    kubectl -n ${NAMESPACE} exec \"\$p\" -c openvox-server -- grep -q 'profile::nginx' /etc/puppetlabs/puppet/enc-nodes/${AGENT_CERTNAME}.yaml || exit 1
  done
)"
AGENT_OUT=""
AGENT_RC=0
AGENT_OUT=$(docker exec "${AGENT_CONTAINER}" /opt/puppetlabs/bin/puppet agent -t 2>&1) || AGENT_RC=$?
if [ "${AGENT_RC}" -eq 0 ] || [ "${AGENT_RC}" -eq 2 ]; then
  pass "External Docker agent 'puppet agent -t' succeeded (exit ${AGENT_RC})"
else
  fail "External Docker agent 'puppet agent -t' failed (exit ${AGENT_RC}): ${AGENT_OUT}"
fi

NODE_TXT=$(docker exec "${AGENT_CONTAINER}" cat /etc/voxkube-node.txt 2>/dev/null || true)
NGINX_CONF=$(docker exec "${AGENT_CONTAINER}" cat /etc/voxkube-nginx.conf 2>/dev/null || true)
assert_contains "Demo site.pp applied /etc/voxkube-node.txt with Role: webserver" "${NODE_TXT}" "Role: webserver"
assert_contains "ENC profile::nginx applied /etc/voxkube-nginx.conf with listen 8088" "${NGINX_CONF}" "listen 8088;"

if wait_for "VoxNode Phase=Active (reported in OpenVox DB)" 90 "[ \"\$(kubectl -n ${NAMESPACE} get vn ${AGENT_CERTNAME} -o jsonpath='{.status.phase}')\" = 'Active' ]"; then
  pass "VoxNode transitioned Signed -> Active from OpenVox DB check-in"
fi
LAST_REPORT=$(kubectl -n "${NAMESPACE}" get vn "${AGENT_CERTNAME}" -o jsonpath='{.status.lastReportStatus}')
if [ "${LAST_REPORT}" = "changed" ] || [ "${LAST_REPORT}" = "unchanged" ]; then
  pass "VoxNode lastReportStatus populated (=${LAST_REPORT})"
else
  fail "VoxNode lastReportStatus unexpected: got '${LAST_REPORT}', want 'changed' or 'unchanged'"
fi

# Verify OpenVox DB certificate-allowlist rejects a signed Puppet agent certificate on mTLS 8081
AGENT_TLS_TMP=$(mktemp -d)
docker cp "${AGENT_CONTAINER}:/etc/puppetlabs/puppet/ssl/certs/ca.pem" "${AGENT_TLS_TMP}/ca.pem"
docker cp "${AGENT_CONTAINER}:/etc/puppetlabs/puppet/ssl/certs/${AGENT_CERTNAME}.pem" "${AGENT_TLS_TMP}/cert.pem"
docker cp "${AGENT_CONTAINER}:/etc/puppetlabs/puppet/ssl/private_keys/${AGENT_CERTNAME}.pem" "${AGENT_TLS_TMP}/key.pem"
DB_AGENT_CODE=$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' \
  --resolve "${CLUSTER}-db:8081:${DB_POD_IP}" \
  --cacert "${AGENT_TLS_TMP}/ca.pem" \
  --cert "${AGENT_TLS_TMP}/cert.pem" \
  --key "${AGENT_TLS_TMP}/key.pem" \
  "https://${CLUSTER}-db:8081/pdb/query/v4/nodes" || true)
rm -rf "${AGENT_TLS_TMP}"
assert_eq "OpenVox DB certificate-allowlist rejects agent cert on mTLS 8081 (HTTP 403)" "${DB_AGENT_CODE}" "403"

# Verify live kube-apiserver CRD CEL validation + DuplicateCertname / ReservedCertname runtime guards
if kubectl -n "${NAMESPACE}" apply --dry-run=server -f - >/dev/null 2>&1 <<EOF
apiVersion: voxkube.io/v1alpha1
kind: VoxNode
metadata:
  name: bad-upper
spec:
  clusterRef: ${CLUSTER}
  certname: Web01.E2E.Local
EOF
then
  fail "CRD schema unexpectedly accepted uppercase certname"
else
  pass "CRD schema rejected uppercase certname on kube-apiserver"
fi

if kubectl -n "${NAMESPACE}" patch vn "${AGENT_CERTNAME}" --type=merge -p '{"spec":{"certname":"renamed.e2e.local"}}' >/dev/null 2>&1; then
  fail "CRD CEL rule unexpectedly allowed mutating VoxNode.spec.certname"
else
  pass "CRD CEL rule rejected mutating VoxNode.spec.certname"
fi

if kubectl -n "${NAMESPACE}" apply --dry-run=server -f - >/dev/null 2>&1 <<EOF
apiVersion: voxkube.io/v1alpha1
kind: VoxCluster
metadata:
  name: bad-psk
spec:
  ca:
    autosignMode: psk
EOF
then
  fail "CRD CEL rule unexpectedly accepted autosignMode=psk without pskSecretRef"
else
  pass "CRD CEL rule rejected autosignMode=psk without pskSecretRef"
fi

if kubectl -n "${NAMESPACE}" apply --dry-run=server -f - >/dev/null 2>&1 <<EOF
apiVersion: voxkube.io/v1alpha1
kind: VoxCluster
metadata:
  name: bad-ext-pg
spec:
  database:
    postgres:
      mode: external
EOF
then
  fail "CRD CEL rule unexpectedly accepted external postgres without host/credentialsSecretRef"
else
  pass "CRD CEL rule rejected external postgres without host/credentialsSecretRef"
fi

# DuplicateCertname guard: second VoxNode for web01.e2e.local must stay inert and delete without cleaning owner
kubectl -n "${NAMESPACE}" apply -f - <<EOF
apiVersion: voxkube.io/v1alpha1
kind: VoxNode
metadata:
  name: dup-web01
spec:
  clusterRef: ${CLUSTER}
  certname: ${AGENT_CERTNAME}
  state: Active
EOF
if wait_for "Duplicate VoxNode reported DuplicateCertname" 30 "[ \"\$(kubectl -n ${NAMESPACE} get vn dup-web01 -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].reason}')\" = 'DuplicateCertname' ]"; then
  pass "Duplicate VoxNode rejected with DuplicateCertname"
fi
kubectl -n "${NAMESPACE}" delete vn dup-web01 --timeout=30s >/dev/null
OWNER_PHASE=$(kubectl -n "${NAMESPACE}" get vn "${AGENT_CERTNAME}" -o jsonpath='{.status.phase}')
assert_eq "Deleting duplicate VoxNode left owning VoxNode Active" "${OWNER_PHASE}" "Active"

# ReservedCertname CEL guard (#67): *.svc / *.svc.cluster.local rejected at admission by kube-apiserver
for reserved_cn in "${CLUSTER}.${NAMESPACE}.svc" "x.svc.cluster.local"; do
  if kubectl -n "${NAMESPACE}" apply --dry-run=server -f - >/dev/null 2>&1 <<EOF
apiVersion: voxkube.io/v1alpha1
kind: VoxNode
metadata:
  name: reserved-svc
spec:
  clusterRef: ${CLUSTER}
  certname: ${reserved_cn}
  state: Active
EOF
  then
    fail "CRD CEL rule unexpectedly accepted reserved certname ${reserved_cn}"
  else
    pass "CRD CEL rule rejected reserved certname ${reserved_cn} on kube-apiserver"
  fi
done

log "6. Testing Git/g10k code sync: httpsToken + synchronizedRollout + Hiera Sensitive + sync-now"
kubectl -n "${NAMESPACE}" patch vc "${CLUSTER}" --type=merge -p "{
  \"spec\": {
    \"code\": {
      \"mode\": \"git\",
      \"git\": {
        \"remote\": \"http://git-server.${INFRA_NS}.svc.cluster.local:8080/git/control.git\",
        \"authType\": \"httpsToken\",
        \"credentialsSecretRef\": \"e2e-git-https\",
        \"pollInterval\": \"15s\",
        \"synchronizedRollout\": true,
        \"generateTypes\": true
      }
    }
  }
}"

if wait_for "VoxCluster GitSynced" 90 "[ \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.conditions[?(@.type==\"CodeReady\")].reason}')\" = 'GitSynced' ]"; then
  pass "VoxCluster switched to GitSynced via httpsToken"
fi
kubectl -n "${NAMESPACE}" rollout status "deployment/${CLUSTER}-server" --timeout=240s
pass "VoxCluster rolled out Git control-repo via httpsToken + g10k-init"

COMMIT1=$(kubectl -n "${NAMESPACE}" get vc "${CLUSTER}" -o jsonpath='{.status.observedCommit}')
GIT_HEAD=$(kubectl -n "${INFRA_NS}" exec deploy/git-server -- git --git-dir=/srv/git/control.git rev-parse HEAD)
assert_eq "VoxCluster observedCommit matches Git HEAD" "${COMMIT1}" "${GIT_HEAD}"

# Run puppet agent -t against the Git control-repo (which also reads Hiera Sensitive secret_token)
AGENT_RC=0
AGENT_OUT=$(docker exec "${AGENT_CONTAINER}" /opt/puppetlabs/bin/puppet agent -t 2>&1) || AGENT_RC=$?
if [ "${AGENT_RC}" -eq 0 ] || [ "${AGENT_RC}" -eq 2 ]; then
  pass "Agent applied Git-deployed catalog (exit ${AGENT_RC})"
else
  fail "Agent failed on Git-deployed catalog (exit ${AGENT_RC}): ${AGENT_OUT}"
fi
GIT_TXT=$(docker exec "${AGENT_CONTAINER}" cat /etc/voxkube-git.txt 2>/dev/null || true)
SECRET_TXT=$(docker exec "${AGENT_CONTAINER}" cat /etc/voxkube-secret.txt 2>/dev/null || true)
EXPORTER_ENV=$(docker exec "${AGENT_CONTAINER}" cat /etc/node_exporter/exporter.env 2>/dev/null || true)
assert_contains "Git site.pp applied GitRev=v1 & HasSecret=yes" "${GIT_TXT}" "GitRev=v1"
assert_contains "Git site.pp found Hiera Sensitive secret" "${GIT_TXT}" "HasSecret=yes"
assert_eq "Hiera Sensitive secret written to /etc/voxkube-secret.txt" "${SECRET_TXT}" "super-secret-e2e-value"
assert_not_contains "Sensitive secret value NOT leaked in puppet agent output" "${AGENT_OUT}" "super-secret-e2e-value"
assert_contains "Puppetfile stdlib file_line + env Hiera configured /etc/node_exporter/exporter.env" "${EXPORTER_ENV}" "NODE_EXPORTER_PORT=9100"
if docker exec "${AGENT_CONTAINER}" pgrep -x node_exporter >/dev/null 2>&1; then
  pass "Puppet role::webserver / profile::node_exporter started real node_exporter daemon"
else
  fail "node_exporter process is not running inside ${AGENT_CONTAINER}"
fi

# Push commit v2 and verify synchronized rollout updates observedCommit and rolls compilers
kubectl -n "${INFRA_NS}" exec deploy/git-server -- sh -eu -c '
W=/tmp/bump
rm -rf "$W"
git clone /srv/git/control.git "$W"
cd "$W"
git config user.email "e2e@voxkube.local"
git config user.name "VoxKube E2E"
sed -i "s/GitRev=v1/GitRev=v2/" manifests/site.pp
git commit -am "Bump to v2"
git push origin production
rm -rf "$W"
' >/dev/null 2>&1
GIT_HEAD2=$(kubectl -n "${INFRA_NS}" exec deploy/git-server -- git --git-dir=/srv/git/control.git rev-parse HEAD)

if wait_for "VoxCluster picked up Git commit v2" 90 "[ \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.observedCommit}')\" = '${GIT_HEAD2}' ]"; then
  pass "Synchronized poller detected commit v2 (${GIT_HEAD2:0:12})"
fi
kubectl -n "${NAMESPACE}" rollout status "deployment/${CLUSTER}-server" --timeout=180s
AGENT_RC=0
docker exec "${AGENT_CONTAINER}" /opt/puppetlabs/bin/puppet agent -t >/dev/null 2>&1 || AGENT_RC=$?
GIT_TXT2=$(docker exec "${AGENT_CONTAINER}" cat /etc/voxkube-git.txt 2>/dev/null || true)
assert_contains "Agent received GitRev=v2 after synchronized rollout" "${GIT_TXT2}" "GitRev=v2"

# Test spec.code.git.branches: create an unrelated branch dev_ignored and verify g10k only deploys
# production and pushes to dev_ignored do NOT roll the compilers.
kubectl -n "${INFRA_NS}" exec deploy/git-server -- sh -eu -c '
W=/tmp/branch-test
rm -rf "$W"
git clone /srv/git/control.git "$W"
cd "$W"
git config user.email "e2e@voxkube.local"
git config user.name "VoxKube E2E"
git checkout -b dev_ignored
echo "# dev only" >> manifests/site.pp
git commit -am "Create dev_ignored branch"
git push origin dev_ignored
rm -rf "$W"
' >/dev/null 2>&1

kubectl -n "${NAMESPACE}" patch vc "${CLUSTER}" --type=merge -p '{"spec":{"code":{"git":{"branches":["production"]}}}}'
wait_for "g10k ConfigMap updated with filter_regex for production" 30 "kubectl -n ${NAMESPACE} get cm ${CLUSTER}-g10k -o jsonpath='{.data.g10k\.yaml}' | grep -qF 'filter_regex'"
wait_for "server Deployment updated with VOXKUBE_GIT_BRANCHES" 30 "kubectl -n ${NAMESPACE} get deploy ${CLUSTER}-server -o json | grep -qF 'VOXKUBE_GIT_BRANCHES'"
kubectl -n "${NAMESPACE}" rollout status "deployment/${CLUSTER}-server" --timeout=240s

DEPLOYED_ENVS=$(kubectl -n "${NAMESPACE}" exec "deployment/${CLUSTER}-server" -c openvox-server -- ls -1 /etc/puppetlabs/code/environments)
assert_contains "spec.code.git.branches deployed production environment" "${DEPLOYED_ENVS}" "production"
assert_not_contains "spec.code.git.branches excluded dev_ignored environment" "${DEPLOYED_ENVS}" "dev_ignored"

REV_BEFORE_DEV=$(kubectl -n "${NAMESPACE}" get deploy "${CLUSTER}-server" -o jsonpath='{.spec.template.metadata.annotations.voxkube\.io/code-revision}')
kubectl -n "${INFRA_NS}" exec deploy/git-server -- sh -eu -c '
W=/tmp/branch-bump
rm -rf "$W"
git clone -b dev_ignored /srv/git/control.git "$W"
cd "$W"
git config user.email "e2e@voxkube.local"
git config user.name "VoxKube E2E"
echo "# second dev commit" >> manifests/site.pp
git commit -am "Update dev_ignored"
git push origin dev_ignored
rm -rf "$W"
' >/dev/null 2>&1
sleep 20
REV_AFTER_DEV=$(kubectl -n "${NAMESPACE}" get deploy "${CLUSTER}-server" -o jsonpath='{.spec.template.metadata.annotations.voxkube\.io/code-revision}')
assert_eq "Push to unselected branch dev_ignored did NOT change code-revision" "${REV_AFTER_DEV}" "${REV_BEFORE_DEV}"

# Test v0.3.0 Hiera Secret sharding (#37): resize 1 -> 3, verify projected volume, old Secret pruned, and Puppet still reads Sensitive secret
kubectl -n "${NAMESPACE}" patch vc "${CLUSTER}" --type=merge -p '{"spec":{"hieraSecrets":{"shards":3}}}'
if wait_for "VoxCluster status.hieraSecrets.shards=3" 60 "[ \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.hieraSecrets.shards}')\" = '3' ]"; then
  pass "VoxCluster resized Hiera Secrets to 3 shards"
fi
kubectl -n "${NAMESPACE}" rollout status "deployment/${CLUSTER}-server" --timeout=240s

for idx in 0 1 2; do
  if kubectl -n "${NAMESPACE}" get secret "${CLUSTER}-hiera-secrets-s3-${idx}" >/dev/null 2>&1; then
    pass "Shard Secret ${CLUSTER}-hiera-secrets-s3-${idx} exists"
  else
    fail "Shard Secret ${CLUSTER}-hiera-secrets-s3-${idx} missing!"
  fi
done
if wait_for "Old single-shard Secret ${CLUSTER}-hiera-secrets pruned after rollout" 60 "! kubectl -n ${NAMESPACE} get secret ${CLUSTER}-hiera-secrets"; then
  pass "Old single-shard Secret ${CLUSTER}-hiera-secrets pruned after compiler rollout"
fi

HIERA_SHARD_NAMES=$(kubectl -n "${NAMESPACE}" get vc "${CLUSTER}" -o jsonpath='{.status.hieraSecrets.secretNames[*]}')
assert_eq "status.hieraSecrets.secretNames lists all 3 shards" "${HIERA_SHARD_NAMES}" "${CLUSTER}-hiera-secrets-s3-0 ${CLUSTER}-hiera-secrets-s3-1 ${CLUSTER}-hiera-secrets-s3-2"
HIERA_SINGLE_NAME=$(kubectl -n "${NAMESPACE}" get vc "${CLUSTER}" -o jsonpath='{.status.hieraSecretName}')
assert_eq "status.hieraSecretName cleared when shards > 1" "${HIERA_SINGLE_NAME}" ""

PROJ_SOURCES=$(kubectl -n "${NAMESPACE}" get deploy "${CLUSTER}-server" -o jsonpath="{.spec.template.spec.volumes[?(@.name=='hiera-secrets')].projected.sources[*].secret.name}")
assert_eq "Compiler projected volume merges all 3 shard Secrets" "${PROJ_SOURCES}" "${CLUSTER}-hiera-secrets-s3-0 ${CLUSTER}-hiera-secrets-s3-1 ${CLUSTER}-hiera-secrets-s3-2"

# Remove /etc/voxkube-secret.txt on the agent and confirm Puppet re-populates it from the 3-shard projected volume
docker exec "${AGENT_CONTAINER}" rm -f /etc/voxkube-secret.txt
AGENT_RC=0
AGENT_OUT=$(docker exec "${AGENT_CONTAINER}" /opt/puppetlabs/bin/puppet agent -t 2>&1) || AGENT_RC=$?
if [ "${AGENT_RC}" -eq 0 ] || [ "${AGENT_RC}" -eq 2 ]; then
  pass "Agent run succeeded against 3-shard projected Hiera volume (exit ${AGENT_RC})"
else
  fail "Agent run failed against 3-shard projected Hiera volume (exit ${AGENT_RC}): ${AGENT_OUT}"
fi
SECRET_TXT_SHARDED=$(docker exec "${AGENT_CONTAINER}" cat /etc/voxkube-secret.txt 2>/dev/null || true)
assert_eq "Sensitive Hiera secret re-populated from 3-shard projected volume" "${SECRET_TXT_SHARDED}" "super-secret-e2e-value"
assert_not_contains "Sensitive secret still NOT leaked in agent output with shards=3" "${AGENT_OUT}" "super-secret-e2e-value"

# Test voxkube.io/sync-now rolls compilers even when HEAD did not move
OLD_REV=$(kubectl -n "${NAMESPACE}" get deploy "${CLUSTER}-server" -o jsonpath='{.spec.template.metadata.annotations.voxkube\.io/code-revision}')
SYNC_VAL="e2e-$(date +%s)"
kubectl -n "${NAMESPACE}" annotate vc "${CLUSTER}" "voxkube.io/sync-now=${SYNC_VAL}" --overwrite >/dev/null
if wait_for "sync-now updated code-revision annotation" 60 "[ \"\$(kubectl -n ${NAMESPACE} get deploy ${CLUSTER}-server -o jsonpath='{.spec.template.metadata.annotations.voxkube\.io/code-revision}')\" != '${OLD_REV}' ]"; then
  NEW_REV=$(kubectl -n "${NAMESPACE}" get deploy "${CLUSTER}-server" -o jsonpath='{.spec.template.metadata.annotations.voxkube\.io/code-revision}')
  assert_contains "sync-now appended to code-revision" "${NEW_REV}" "${SYNC_VAL}"
fi
kubectl -n "${NAMESPACE}" rollout status "deployment/${CLUSTER}-server" --timeout=180s

log "7. Testing SSH Git remote (authType: sshKey) under random OpenShift UID 1000720000"
kubectl -n "${NAMESPACE}" patch vc "${CLUSTER}" --type=merge -p "{
  \"spec\": {
    \"code\": {
      \"mode\": \"git\",
      \"git\": {
        \"remote\": \"ssh://git@git-server.${INFRA_NS}.svc.cluster.local:2222/srv/git/control.git\",
        \"authType\": \"sshKey\",
        \"credentialsSecretRef\": \"e2e-git-ssh\",
        \"pollInterval\": \"30s\",
        \"generateTypes\": true
      }
    }
  }
}"
if wait_for "VoxCluster switched to GitSidecar" 60 "[ \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.conditions[?(@.type==\"CodeReady\")].reason}')\" = 'GitSidecar' ]"; then
  pass "VoxCluster detected SSH remote and selected GitSidecar mode"
fi
if kubectl -n "${NAMESPACE}" rollout status "deployment/${CLUSTER}-server" --timeout=240s; then
  pass "SSH g10k-init + g10k-sync sidecar succeeded under random UID 1000720000"
else
  fail "SSH g10k-init + g10k-sync rollout failed under random UID 1000720000"
fi

log "8. Testing VoxDiscovery (selector.classes=[profile::node_exporter], EndpointSlices, live node_exporter scrape, targetLabels validation)"
kubectl -n "${NAMESPACE}" label vn "${AGENT_CERTNAME}" \
  monitoring.voxkube.io/alerts=false \
  monitoring.voxkube.io/team=platform \
  monitoring.voxkube.io/unlisted=yes \
  --overwrite

kubectl -n "${NAMESPACE}" apply -f - <<EOF
apiVersion: voxkube.io/v1alpha1
kind: VoxDiscovery
metadata:
  name: e2e-node-exporter
spec:
  clusterRef: ${CLUSTER}
  syncInterval: 15s
  selector:
    environment: production
    classes:
      - profile::node_exporter
  endpointLabels:
    role: trusted.extensions.pp_role
    os: os.family
  ports:
    - name: metrics
      port: 9100
      protocol: TCP
  serviceMonitor:
    enabled: true
    tls:
      enabled: true
      mode: openvoxCA
    targetLabels:
      env: e2e
EOF

if wait_for "VoxDiscovery exported 1 node matching class profile::node_exporter" 90 "[ \"\$(kubectl -n ${NAMESPACE} get vd e2e-node-exporter -o jsonpath='{.status.discoveredNodes}')\" = '1' ]"; then
  pass "VoxDiscovery exported ${AGENT_CERTNAME} via selector.classes=[profile::node_exporter]"
fi
if wait_for "VoxDiscovery minted openvoxCA scraper TLS Secret" 30 "kubectl -n ${NAMESPACE} get secret e2e-node-exporter-prometheus-scraper-tls"; then
  pass "VoxDiscovery minted e2e-node-exporter-prometheus-scraper-tls"
fi

SLICE_JSON=$(kubectl -n "${NAMESPACE}" get endpointslice -l "kubernetes.io/service-name=e2e-node-exporter" -o json)
assert_contains "EndpointSlice nodeName is certname" "${SLICE_JSON}" "\"nodeName\": \"${AGENT_CERTNAME}\""
assert_contains "EndpointSlice label.voxkube.io/role=webserver from trusted.extensions.pp_role" "${SLICE_JSON}" '"label.voxkube.io/role": "webserver"'
assert_contains "EndpointSlice label.voxkube.io/os=RedHat from os.family" "${SLICE_JSON}" '"label.voxkube.io/os": "RedHat"'
assert_contains "EndpointSlice label.voxkube.io/alerts=false from VoxNode label" "${SLICE_JSON}" '"label.voxkube.io/alerts": "false"'
assert_contains "EndpointSlice label.voxkube.io/team=platform from VoxNode label" "${SLICE_JSON}" '"label.voxkube.io/team": "platform"'

# Live-scrape the actual IP:port published by VoxDiscovery's EndpointSlice
EP_IP=$(printf '%s' "${SLICE_JSON}" | jq -r '.items[0].endpoints[0].addresses[0] // empty')
EP_PORT=$(printf '%s' "${SLICE_JSON}" | jq -r '.items[0].ports[0].port // empty')
SCRAPE_OUT=$(curl -fsS --max-time 5 "http://${EP_IP}:${EP_PORT}/metrics" 2>&1 || true)
assert_contains "Live scrape of EndpointSlice ${EP_IP}:${EP_PORT}/metrics returned real node_exporter metrics" "${SCRAPE_OUT}" "node_uname_info{"
assert_contains "Live scrape returned Puppet textfile metric voxkube_managed_node_info" "${SCRAPE_OUT}" "voxkube_managed_node_info{cluster=\"${CLUSTER}\",role=\"webserver\"} 1"

# Verify invalid targetLabels key is rejected with InvalidLabels
kubectl -n "${NAMESPACE}" apply -f - <<EOF
apiVersion: voxkube.io/v1alpha1
kind: VoxDiscovery
metadata:
  name: e2e-bad-labels
spec:
  clusterRef: ${CLUSTER}
  ports:
    - name: metrics
      port: 9100
  serviceMonitor:
    targetLabels:
      _bad_key: "x"
EOF
if wait_for "InvalidLabels reported on bad targetLabels" 30 "[ \"\$(kubectl -n ${NAMESPACE} get vd e2e-bad-labels -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].reason}')\" = 'InvalidLabels' ]"; then
  pass "VoxDiscovery rejected invalid targetLabels key '_bad_key' with InvalidLabels"
fi
kubectl -n "${NAMESPACE}" delete vd e2e-bad-labels >/dev/null

log "9. Testing Operator Prometheus Metrics (/metrics): node labels + certificate expiry metrics (#56)"
OP_POD_IP=$(kubectl -n "${NAMESPACE}" get pod -l app.kubernetes.io/name=voxkube-operator -o jsonpath='{.items[0].status.podIP}')
METRICS=$(curl -fsS --max-time 5 "http://${OP_POD_IP}:8080/metrics")
NODE_METRIC_LINE=$(printf '%s\n' "${METRICS}" | grep "voxkube_node_active{" | grep "${AGENT_CERTNAME}" || true)
assert_contains "voxkube_node_active exported for ${AGENT_CERTNAME}" "${NODE_METRIC_LINE}" "certname=\"${AGENT_CERTNAME}\""
assert_contains "Allowlisted label alerts=\"false\" present" "${NODE_METRIC_LINE}" 'alerts="false"'
assert_contains "Allowlisted label team=\"platform\" present" "${NODE_METRIC_LINE}" 'team="platform"'
assert_not_contains "Non-allowlisted label unlisted NOT exported" "${NODE_METRIC_LINE}" 'unlisted='
assert_contains "voxkube_node_last_report_failed exported" "${METRICS}" "voxkube_node_last_report_failed{"
assert_contains "voxkube_node_last_seen_timestamp_seconds exported" "${METRICS}" "voxkube_node_last_seen_timestamp_seconds{"

# Verify v0.3.1 certificate expiry metrics (#56) against actual X.509 certificates
metric_epoch() {
  local pattern="$1"
  local line
  line=$(printf '%s\n' "${METRICS}" | grep -F "${pattern}" | head -n 1 || true)
  if [ -n "${line}" ]; then
    printf '%s\n' "${line}" | awk '{printf "%.0f", $NF}'
  fi
}

CA_CERT_END=$(kubectl -n "${NAMESPACE}" get secret "${CLUSTER}-ca-tls" -o jsonpath='{.data.ca\.crt}' | base64 -d | openssl x509 -enddate -noout | cut -d= -f2)
CA_CERT_EPOCH=$(date -u -d "${CA_CERT_END}" +%s)
CA_METRIC_EPOCH=$(metric_epoch "voxkube_ca_certificate_expiry_timestamp_seconds{cluster=\"${CLUSTER}\",namespace=\"${NAMESPACE}\"}")
assert_eq "voxkube_ca_certificate_expiry_timestamp_seconds matches ca.crt NotAfter" "${CA_METRIC_EPOCH}" "${CA_CERT_EPOCH}"

for comp in ca server db; do
  COMP_LINE=$(printf '%s\n' "${METRICS}" | grep -F "voxkube_service_certificate_expiry_timestamp_seconds{cluster=\"${CLUSTER}\",component=\"${comp}\",namespace=\"${NAMESPACE}\"}" || true)
  assert_contains "voxkube_service_certificate_expiry_timestamp_seconds exported for component=${comp}" "${COMP_LINE}" "component=\"${comp}\""
done

SCRAPER_CERT_END=$(kubectl -n "${NAMESPACE}" get secret "e2e-node-exporter-prometheus-scraper-tls" -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -enddate -noout | cut -d= -f2)
SCRAPER_CERT_EPOCH=$(date -u -d "${SCRAPER_CERT_END}" +%s)
SCRAPER_METRIC_EPOCH=$(metric_epoch "voxkube_discovery_scraper_certificate_expiry_timestamp_seconds{cluster=\"${CLUSTER}\",discovery=\"e2e-node-exporter\",namespace=\"${NAMESPACE}\"}")
assert_eq "voxkube_discovery_scraper_certificate_expiry_timestamp_seconds matches scraper tls.crt NotAfter" "${SCRAPER_METRIC_EPOCH}" "${SCRAPER_CERT_EPOCH}"

CRL_LINE=$(printf '%s\n' "${METRICS}" | grep -F "voxkube_crl_next_update_timestamp_seconds{cluster=\"${CLUSTER}\",namespace=\"${NAMESPACE}\"}" || true)
assert_contains "voxkube_crl_next_update_timestamp_seconds exported" "${CRL_LINE}" "cluster=\"${CLUSTER}\""

VN_NOT_AFTER=$(kubectl -n "${NAMESPACE}" get vn "${AGENT_CERTNAME}" -o jsonpath='{.status.certificateNotAfter}')
assert_contains "VoxNode.status.certificateNotAfter populated from CA certificate_status" "${VN_NOT_AFTER}" "T"
VN_NOT_AFTER_EPOCH=$(date -u -d "${VN_NOT_AFTER}" +%s)
AGENT_CERT_END=$(docker exec "${AGENT_CONTAINER}" openssl x509 -in "/etc/puppetlabs/puppet/ssl/certs/${AGENT_CERTNAME}.pem" -enddate -noout | cut -d= -f2)
AGENT_CERT_EPOCH=$(date -u -d "${AGENT_CERT_END}" +%s)
assert_eq "VoxNode.status.certificateNotAfter matches real agent cert NotAfter" "${VN_NOT_AFTER_EPOCH}" "${AGENT_CERT_EPOCH}"

NODE_EXP_LINE=$(printf '%s\n' "${METRICS}" | grep "voxkube_node_certificate_expiry_timestamp_seconds{" | grep "${AGENT_CERTNAME}" || true)
assert_contains "voxkube_node_certificate_expiry_timestamp_seconds carries allowlisted alerts label" "${NODE_EXP_LINE}" 'alerts="false"'
NODE_EXP_EPOCH=$(printf '%s\n' "${NODE_EXP_LINE}" | awk '{printf "%.0f", $NF}')
assert_eq "voxkube_node_certificate_expiry_timestamp_seconds matches agent cert NotAfter" "${NODE_EXP_EPOCH}" "${AGENT_CERT_EPOCH}"

log "10. Testing voxkube.io/paused annotation (#57): cascade, spec freeze, paused deletion hold, skip-cleanup, unpause"
kubectl -n "${NAMESPACE}" apply -f - <<EOF
apiVersion: voxkube.io/v1alpha1
kind: VoxNode
metadata:
  name: paused-del.e2e.local
spec:
  clusterRef: ${CLUSTER}
  certname: paused-del.e2e.local
  state: PendingApproval
---
apiVersion: voxkube.io/v1alpha1
kind: VoxNode
metadata:
  name: paused-skip.e2e.local
spec:
  clusterRef: ${CLUSTER}
  certname: paused-skip.e2e.local
  state: PendingApproval
EOF
wait_for "paused-del.e2e.local has finalizer" 30 "kubectl -n ${NAMESPACE} get vn paused-del.e2e.local -o jsonpath='{.metadata.finalizers[*]}' | grep -qF 'voxkube.io/node-cleanup'"
wait_for "paused-skip.e2e.local has finalizer" 30 "kubectl -n ${NAMESPACE} get vn paused-skip.e2e.local -o jsonpath='{.metadata.finalizers[*]}' | grep -qF 'voxkube.io/node-cleanup'"

# Pause the VoxCluster and verify cascade to VoxNode and VoxDiscovery
kubectl -n "${NAMESPACE}" annotate vc "${CLUSTER}" voxkube.io/paused=true --overwrite >/dev/null
if wait_for "VoxCluster Paused=True/AnnotationSet" 30 "[ \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.conditions[?(@.type==\"Paused\")].reason}')\" = 'AnnotationSet' ]"; then
  pass "VoxCluster entered Paused=True (AnnotationSet)"
fi
if wait_for "VoxNode ${AGENT_CERTNAME} Paused=True/ClusterPaused" 30 "[ \"\$(kubectl -n ${NAMESPACE} get vn ${AGENT_CERTNAME} -o jsonpath='{.status.conditions[?(@.type==\"Paused\")].reason}')\" = 'ClusterPaused' ]"; then
  pass "VoxCluster pause cascaded to VoxNode ${AGENT_CERTNAME} (ClusterPaused)"
fi
if wait_for "VoxDiscovery e2e-node-exporter Paused=True/ClusterPaused" 30 "[ \"\$(kubectl -n ${NAMESPACE} get vd e2e-node-exporter -o jsonpath='{.status.conditions[?(@.type==\"Paused\")].reason}')\" = 'ClusterPaused' ]"; then
  pass "VoxCluster pause cascaded to VoxDiscovery e2e-node-exporter (ClusterPaused)"
fi

# Spec changes must not be applied while paused
kubectl -n "${NAMESPACE}" patch vc "${CLUSTER}" --type=merge -p '{"spec":{"server":{"replicas":3}}}' >/dev/null
sleep 10
PAUSED_REPLICAS=$(kubectl -n "${NAMESPACE}" get deploy "${CLUSTER}-server" -o jsonpath='{.spec.replicas}')
assert_eq "spec.server.replicas=3 NOT applied to Deployment while paused" "${PAUSED_REPLICAS}" "2"

# Deleting a VoxNode while paused holds its finalizer until unpause (and mentions skip-cleanup)
kubectl -n "${NAMESPACE}" delete vn paused-del.e2e.local --wait=false >/dev/null
if wait_for "paused-del.e2e.local Paused condition mentions skip-cleanup" 30 "kubectl -n ${NAMESPACE} get vn paused-del.e2e.local -o jsonpath='{.status.conditions[?(@.type==\"Paused\")].message}' | grep -qF 'voxkube.io/skip-cleanup'"; then
  pass "Paused deletion held finalizer and documented voxkube.io/skip-cleanup"
fi
sleep 5
if kubectl -n "${NAMESPACE}" get vn paused-del.e2e.local >/dev/null 2>&1; then
  pass "paused-del.e2e.local remains held while VoxCluster is paused"
else
  fail "paused-del.e2e.local was unexpectedly deleted while paused!"
fi

# skip-cleanup releases a paused VoxNode immediately
kubectl -n "${NAMESPACE}" annotate vn paused-skip.e2e.local voxkube.io/skip-cleanup=true --overwrite >/dev/null
kubectl -n "${NAMESPACE}" delete vn paused-skip.e2e.local --wait=false >/dev/null
if wait_for "paused-skip.e2e.local released immediately with skip-cleanup" 30 "! kubectl -n ${NAMESPACE} get vn paused-skip.e2e.local >/dev/null 2>&1"; then
  pass "voxkube.io/skip-cleanup=true released paused VoxNode immediately"
fi

# Unpause the VoxCluster: queued spec change applies, Paused conditions clear, held deletion completes
kubectl -n "${NAMESPACE}" annotate vc "${CLUSTER}" voxkube.io/paused- >/dev/null
if wait_for "Queued spec.server.replicas=3 applied after unpause" 45 "[ \"\$(kubectl -n ${NAMESPACE} get deploy ${CLUSTER}-server -o jsonpath='{.spec.replicas}')\" = '3' ]"; then
  pass "Queued spec.server.replicas=3 applied on unpause"
fi
# Scale back to 2 immediately to keep VPS memory usage lean
kubectl -n "${NAMESPACE}" patch vc "${CLUSTER}" --type=merge -p '{"spec":{"server":{"replicas":2}}}' >/dev/null
wait_for "Deployment scaled back to 2 replicas" 45 "[ \"\$(kubectl -n ${NAMESPACE} get deploy ${CLUSTER}-server -o jsonpath='{.spec.replicas}')\" = '2' ]"

if wait_for "VoxCluster Paused condition removed after unpause" 30 "[ -z \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.conditions[?(@.type==\"Paused\")].status}')\" ]"; then
  pass "VoxCluster Paused condition removed on unpause"
fi
if wait_for "VoxNode Paused condition removed after unpause" 30 "[ -z \"\$(kubectl -n ${NAMESPACE} get vn ${AGENT_CERTNAME} -o jsonpath='{.status.conditions[?(@.type==\"Paused\")].status}')\" ]"; then
  pass "VoxNode ${AGENT_CERTNAME} Paused condition removed on unpause"
fi
if wait_for "VoxDiscovery Paused condition removed after unpause" 30 "[ -z \"\$(kubectl -n ${NAMESPACE} get vd e2e-node-exporter -o jsonpath='{.status.conditions[?(@.type==\"Paused\")].status}')\" ]"; then
  pass "VoxDiscovery e2e-node-exporter Paused condition removed on unpause"
fi
if wait_for "Held VoxNode paused-del.e2e.local cleaned and deleted after unpause" 60 "! kubectl -n ${NAMESPACE} get vn paused-del.e2e.local >/dev/null 2>&1"; then
  pass "Held VoxNode paused-del.e2e.local cleaned up and released on unpause"
fi

log "11. Testing VoxNode Revocation -> ENC/Hiera removal -> CRL sync & rollout even while reconcile fails (#69, #73) -> live TLS rejection"
AGENT_SERIAL=$(docker exec "${AGENT_CONTAINER}" openssl x509 -in "/etc/puppetlabs/puppet/ssl/certs/${AGENT_CERTNAME}.pem" -serial -noout | cut -d= -f2 | tr '[:lower:]' '[:upper:]' | sed 's/^0*//')
CRL_HASH_BEFORE=$(kubectl -n "${NAMESPACE}" get deploy "${CLUSTER}-server" -o jsonpath='{.spec.template.metadata.annotations.voxkube\.io/crl-hash}')
TLS_HASH_BEFORE=$(kubectl -n "${NAMESPACE}" get deploy "${CLUSTER}-server" -o jsonpath='{.spec.template.metadata.annotations.voxkube\.io/tls-hash}')
if [ -n "${CRL_HASH_BEFORE}" ]; then
  pass "Compiler Deployment carries voxkube.io/crl-hash before revocation (=${CRL_HASH_BEFORE:0:12})"
else
  fail "Compiler Deployment missing voxkube.io/crl-hash annotation!"
fi
DB_CRL_HASH=$(kubectl -n "${NAMESPACE}" get deploy "${CLUSTER}-db" -o jsonpath='{.spec.template.metadata.annotations.voxkube\.io/crl-hash}')
assert_eq "DB Deployment omits voxkube.io/crl-hash when certificateAllowlist is empty" "${DB_CRL_HASH}" ""

# Point code.git.credentialsSecretRef at a missing Secret so reconcileCode fails, then revoke a node:
# rollPodsOnNewCRL (#73) must still update voxkube.io/crl-hash on the compilers.
kubectl -n "${NAMESPACE}" patch vc "${CLUSTER}" --type=merge -p "{
  \"spec\": {
    \"code\": {
      \"mode\": \"git\",
      \"git\": {
        \"remote\": \"http://git-server.${INFRA_NS}.svc.cluster.local:8080/git/control.git\",
        \"authType\": \"httpsToken\",
        \"credentialsSecretRef\": \"missing-git-creds\"
      }
    }
  }
}" >/dev/null
if wait_for "VoxCluster Ready=False due to missing Git credentials Secret" 60 "[ \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = 'False' ]"; then
  pass "VoxCluster reconcile failing (Ready=False) with missing Git credentials Secret"
fi

kubectl -n "${NAMESPACE}" patch vn "${AGENT_CERTNAME}" --type=merge -p '{"spec":{"state":"Revoked"}}'
if wait_for "VoxNode Phase=Revoked" 60 "[ \"\$(kubectl -n ${NAMESPACE} get vn ${AGENT_CERTNAME} -o jsonpath='{.status.phase}')\" = 'Revoked' ]"; then
  pass "VoxNode transitioned to Phase=Revoked"
fi
ENC_AFTER_REVOKE=$(kubectl -n "${NAMESPACE}" get cm "${CLUSTER}-enc-nodes" -o jsonpath='{.data}')
assert_not_contains "Revoked node removed from ENC ConfigMap" "${ENC_AFTER_REVOKE}" "${AGENT_CERTNAME}"

# Trigger CRL sync and verify the revoked serial reaches <cluster>-server-tls and rolls compilers via voxkube.io/crl-hash
# even while reconcileCode is failing.
kubectl -n "${NAMESPACE}" annotate vc "${CLUSTER}" "voxkube.io/sync-now=crl-$(date +%s)" --overwrite >/dev/null
if wait_for "Revoked serial ${AGENT_SERIAL} synced into ${CLUSTER}-server-tls crl.pem" 60 "kubectl -n ${NAMESPACE} get secret ${CLUSTER}-server-tls -o jsonpath='{.data.crl\.pem}' | base64 -d | openssl crl -text -noout | grep -qiE 'Serial Number: 0*${AGENT_SERIAL}\$'"; then
  pass "Revoked serial ${AGENT_SERIAL} synced into ${CLUSTER}-server-tls crl.pem"
fi
if wait_for "Compiler Deployment voxkube.io/crl-hash updated despite failing reconcile" 45 "[ \"\$(kubectl -n ${NAMESPACE} get deploy ${CLUSTER}-server -o jsonpath='{.spec.template.metadata.annotations.voxkube\.io/crl-hash}')\" != '${CRL_HASH_BEFORE}' ]"; then
  pass "Compiler Deployment voxkube.io/crl-hash changed on CRL update even while reconcileCode failed (#73)"
fi
TLS_HASH_AFTER=$(kubectl -n "${NAMESPACE}" get deploy "${CLUSTER}-server" -o jsonpath='{.spec.template.metadata.annotations.voxkube\.io/tls-hash}')
assert_eq "Compiler Deployment voxkube.io/tls-hash unchanged on CRL rollout" "${TLS_HASH_AFTER}" "${TLS_HASH_BEFORE}"
kubectl -n "${NAMESPACE}" rollout status "deployment/${CLUSTER}-server" --timeout=240s
pass "Compilers rolled out with updated CRL"

# Verify compilers actively reject the revoked agent's mTLS handshake
REVOKE_RC=0
REVOKE_OUT=$(docker exec "${AGENT_CONTAINER}" /opt/puppetlabs/bin/puppet agent -t 2>&1) || REVOKE_RC=$?
if [ "${REVOKE_RC}" -ne 0 ] && [ "${REVOKE_RC}" -ne 2 ]; then
  pass "Compilers rejected revoked agent mTLS connection (exit ${REVOKE_RC})"
else
  fail "Compilers STILL accepted revoked agent certificate after CRL rollout! Output: $(printf '%s' "${REVOKE_OUT}" | head -c 300)"
fi
# JDK JSSE/Jetty maps CertPathValidator CRL revocation failures to TLS alert certificate_unknown (or certificate_revoked)
if grep -qiE "certificate revoked|alert certificate unknown|sslv3 alert" <<< "${REVOKE_OUT}"; then
  pass "Revoked agent TLS handshake failed with expected certificate alert"
else
  fail "Revoked agent error did not report a TLS certificate alert: $(printf '%s' "${REVOKE_OUT}" | head -c 300)"
fi
assert_not_contains "Revoked agent received no compiled catalog" "${REVOKE_OUT}" "Applied catalog"

# Restore valid Git credentials Secret and confirm VoxCluster recovers to Phase=Running
kubectl -n "${NAMESPACE}" patch vc "${CLUSTER}" --type=merge -p '{"spec":{"code":{"git":{"credentialsSecretRef":"e2e-git-https"}}}}' >/dev/null
if wait_for "VoxCluster recovered to Phase=Running after restoring Git credentials" 90 "[ \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.phase}')\" = 'Running' ]"; then
  pass "VoxCluster recovered to Phase=Running after restoring Git credentials"
fi
kubectl -n "${NAMESPACE}" rollout status "deployment/${CLUSTER}-server" --timeout=240s

log "12. Testing Finalizer hold (CleanupPending when CA down) & clean release when CA returns"
kubectl -n "${NAMESPACE}" scale statefulset "${CLUSTER}-ca" --replicas=0 >/dev/null
wait_for "CA pod terminated" 60 "[ -z \"\$(kubectl -n ${NAMESPACE} get pod -l app.kubernetes.io/instance=${CLUSTER},app.kubernetes.io/component=ca -o name)\" ]"
kubectl -n "${NAMESPACE}" delete vn "${AGENT_CERTNAME}" --wait=false >/dev/null

if wait_for "Deleted VoxNode held by finalizer with CleanupPending" 60 "[ \"\$(kubectl -n ${NAMESPACE} get vn ${AGENT_CERTNAME} -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].reason}')\" = 'CleanupPending' ]"; then
  pass "Finalizer held VoxNode with CleanupPending while CA was down"
fi

# Bring CA back -> finalizer should clean CA, deactivate DB, and release VoxNode
kubectl -n "${NAMESPACE}" scale statefulset "${CLUSTER}-ca" --replicas=1 >/dev/null
kubectl -n "${NAMESPACE}" rollout status "statefulset/${CLUSTER}-ca" --timeout=180s
if wait_for "VoxNode cleaned and deleted after CA returned" 90 "! kubectl -n ${NAMESPACE} get vn ${AGENT_CERTNAME} >/dev/null 2>&1"; then
  pass "VoxNode cleaned on CA + OpenVox DB and finalizer released"
fi

# Trigger a cluster reconcile and verify autoCreateVoxNode does NOT resurrect the cleaned node
kubectl -n "${NAMESPACE}" annotate vc "${CLUSTER}" "voxkube.io/sync-now=post-clean-$(date +%s)" --overwrite >/dev/null
sleep 10
if kubectl -n "${NAMESPACE}" get vn "${AGENT_CERTNAME}" >/dev/null 2>&1; then
  fail "autoCreateVoxNode resurrected deleted node ${AGENT_CERTNAME}!"
else
  pass "autoCreateVoxNode did NOT resurrect cleaned node ${AGENT_CERTNAME}"
fi

log "13. Testing Ruby PSK autosign (pp_preshared_key: bad key rejected, valid key autosigned)"
kubectl -n "${NAMESPACE}" create secret generic e2e-autosign-psk --from-literal=psk="super-psk-e2e-key-2026"
kubectl -n "${NAMESPACE}" patch vc "${CLUSTER}" --type=merge -p '{"spec":{"ca":{"autosignMode":"psk","pskSecretRef":"e2e-autosign-psk"}}}'
wait_for "CA StatefulSet updated with autosign-psk volume" 30 "kubectl -n ${NAMESPACE} get sts ${CLUSTER}-ca -o jsonpath='{.spec.template.spec.volumes[*].name}' | grep -qF 'autosign-psk'"
kubectl -n "${NAMESPACE}" rollout status "statefulset/${CLUSTER}-ca" --timeout=180s

# Wrong pp_preshared_key must NOT be autosigned
BAD_PSK_RC=0
docker run --rm \
  --add-host "puppet-ca.e2e.local:${VPS_IP}" \
  voxkube-e2e-agent:el9 sh -eu -c "
mkdir -p /etc/puppetlabs/puppet
cat <<'CONF' > /etc/puppetlabs/puppet/puppet.conf
[main]
certname = psk-bad.e2e.local
ca_server = puppet-ca.e2e.local
ca_port = ${CA_PORT}
CONF
cat <<'CSR' > /etc/puppetlabs/puppet/csr_attributes.yaml
---
extension_requests:
  pp_preshared_key: wrong-psk-value
CSR
/opt/puppetlabs/bin/puppet ssl bootstrap --waitforcert 0 >/dev/null 2>&1
" || BAD_PSK_RC=$?
if [ "${BAD_PSK_RC}" -ne 0 ]; then
  pass "Ruby PSK autosign rejected CSR with wrong pp_preshared_key"
else
  fail "Ruby PSK autosign unexpectedly signed CSR with wrong pp_preshared_key!"
fi

# Valid pp_preshared_key must be autosigned immediately (keep container for Stage 15 CA survival test)
docker rm -f "${SURVIVE_CONTAINER}" >/dev/null 2>&1 || true
docker run -d --name "${SURVIVE_CONTAINER}" \
  --add-host "puppet.e2e.local:${VPS_IP}" \
  --add-host "puppet-ca.e2e.local:${VPS_IP}" \
  voxkube-e2e-agent:el9 sleep infinity >/dev/null
if docker exec "${SURVIVE_CONTAINER}" sh -eu -c "
mkdir -p /etc/puppetlabs/puppet
cat <<'CONF' > /etc/puppetlabs/puppet/puppet.conf
[main]
certname = psk-ok.e2e.local
server = puppet.e2e.local
serverport = ${SRV_PORT}
ca_server = puppet-ca.e2e.local
ca_port = ${CA_PORT}
environment = production
CONF
cat <<'CSR' > /etc/puppetlabs/puppet/csr_attributes.yaml
---
extension_requests:
  pp_preshared_key: super-psk-e2e-key-2026
CSR
/opt/puppetlabs/bin/puppet ssl bootstrap --waitforcert 15 >/dev/null 2>&1 && test -s /etc/puppetlabs/puppet/ssl/certs/psk-ok.e2e.local.pem
"; then
  pass "Ruby PSK autosign immediately signed CSR with valid pp_preshared_key"
else
  fail "Ruby PSK autosign failed to sign CSR with valid pp_preshared_key!"
fi

log "14. Testing component pruning (database.enabled=false, hieraSecrets.enabled=false), metric cleanup & CA retention"
kubectl -n "${NAMESPACE}" patch vc "${CLUSTER}" --type=merge -p '{
  "spec": {
    "database": { "enabled": false },
    "hieraSecrets": { "enabled": false }
  }
}'
if wait_for "DB + Postgres + DB TLS + all Hiera Shard Secrets pruned" 90 "! kubectl -n ${NAMESPACE} get deploy ${CLUSTER}-db && ! kubectl -n ${NAMESPACE} get sts ${CLUSTER}-postgres && ! kubectl -n ${NAMESPACE} get secret ${CLUSTER}-db-tls && [ -z \"\$(kubectl -n ${NAMESPACE} get secret -l app.kubernetes.io/instance=${CLUSTER},app.kubernetes.io/component=hiera-secrets -o name)\" ]"; then
  pass "pruneDisabledComponents deleted DB Deployment, Postgres StatefulSet, DB TLS Secret, and all Hiera Shard Secrets"
fi
if wait_for "VoxDiscovery stood down with DatabaseDisabled" 60 "[ \"\$(kubectl -n ${NAMESPACE} get vd e2e-node-exporter -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].reason}')\" = 'DatabaseDisabled' ]"; then
  pass "VoxDiscovery stood down cleanly (DatabaseDisabled) and removed EndpointSlices"
fi

# Verify DB and scraper certificate expiry series are forgotten once disabled, while CA/server stay exported
METRICS_AFTER_PRUNE=$(curl -fsS --max-time 5 "http://${OP_POD_IP}:8080/metrics")
assert_not_contains "DB service cert expiry metric dropped when database.enabled=false" "${METRICS_AFTER_PRUNE}" "component=\"db\""
assert_not_contains "Scraper cert expiry metric dropped when VoxDiscovery DatabaseDisabled" "${METRICS_AFTER_PRUNE}" "discovery=\"e2e-node-exporter\""
assert_contains "Server service cert expiry metric still exported after DB disabled" "${METRICS_AFTER_PRUNE}" "component=\"server\""

# Verify CA Secret and CA PVC survived pruning
if kubectl -n "${NAMESPACE}" get secret "${CLUSTER}-ca-tls" >/dev/null 2>&1 && kubectl -n "${NAMESPACE}" get pvc "${CLUSTER}-ca-data" >/dev/null 2>&1; then
  pass "CA Secret (${CLUSTER}-ca-tls) and PVC (${CLUSTER}-ca-data) preserved"
else
  fail "CA Secret or PVC missing after pruning!"
fi

log "15. Testing CA survival across VoxCluster delete & recreate (existing agent runs without re-enrolling)"
CA_FP_BEFORE=$(kubectl -n "${NAMESPACE}" get secret "${CLUSTER}-ca-tls" -o jsonpath='{.data.ca\.crt}' | base64 -d | openssl x509 -fingerprint -sha256 -noout)
kubectl -n "${NAMESPACE}" delete voxdiscovery --all --ignore-not-found --timeout=30s >/dev/null
kubectl -n "${NAMESPACE}" delete voxcluster "${CLUSTER}" --wait=true --timeout=90s >/dev/null
wait_for "deleted VoxCluster pods removed" 60 "[ -z \"\$(kubectl -n ${NAMESPACE} get pods -l app.kubernetes.io/instance=${CLUSTER} -o name 2>/dev/null)\" ]"

if kubectl -n "${NAMESPACE}" get secret "${CLUSTER}-ca-tls" >/dev/null 2>&1 && kubectl -n "${NAMESPACE}" get pvc "${CLUSTER}-ca-data" >/dev/null 2>&1; then
  pass "CA Secret and PVC survived full VoxCluster deletion"
else
  fail "CA Secret or PVC disappeared on VoxCluster deletion!"
fi

# Recreate a lean VoxCluster reusing the retained CA Secret + PVC
kubectl -n "${NAMESPACE}" apply -f - <<EOF
apiVersion: voxkube.io/v1alpha1
kind: VoxCluster
metadata:
  name: ${CLUSTER}
spec:
  code:
    mode: pvc
  ca:
    storageSize: 1Gi
    autosignMode: voxnode
    javaArgs: "-Xms256m -Xmx384m"
  server:
${SERVER_IMAGE_YAML}
    replicas: 1
    maxActiveInstances: 1
    javaArgs: "-Xms512m -Xmx512m"
    securityContext:
      runAsUser: 1000720000
      runAsGroup: 0
  database:
    enabled: false
  hieraSecrets:
    enabled: false
  networking:
    server:
      externalHostname: puppet.e2e.local
      serviceType: NodePort
    ca:
      externalHostname: puppet-ca.e2e.local
      serviceType: NodePort
EOF
if wait_for "Recreated VoxCluster Phase=Running" 240 "[ \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.phase}')\" = 'Running' ]"; then
  pass "Recreated VoxCluster reached Phase=Running reusing retained CA"
fi
CA_FP_AFTER=$(kubectl -n "${NAMESPACE}" get secret "${CLUSTER}-ca-tls" -o jsonpath='{.data.ca\.crt}' | base64 -d | openssl x509 -fingerprint -sha256 -noout)
assert_eq "Recreated VoxCluster kept identical CA certificate fingerprint" "${CA_FP_AFTER}" "${CA_FP_BEFORE}"

SRV_EXT_URL2=$(kubectl -n "${NAMESPACE}" get vc "${CLUSTER}" -o jsonpath='{.status.serverExternalURL}')
SRV_PORT2="${SRV_EXT_URL2##*:}"
docker exec "${SURVIVE_CONTAINER}" sed -i "s/^serverport = .*/serverport = ${SRV_PORT2}/" /etc/puppetlabs/puppet/puppet.conf
SURVIVE_RC=0
SURVIVE_OUT=$(docker exec "${SURVIVE_CONTAINER}" /opt/puppetlabs/bin/puppet agent -t 2>&1) || SURVIVE_RC=$?
if [ "${SURVIVE_RC}" -eq 0 ] || [ "${SURVIVE_RC}" -eq 2 ]; then
  pass "Previously enrolled agent psk-ok.e2e.local ran cleanly against recreated VoxCluster without re-enrolling (exit ${SURVIVE_RC})"
else
  fail "Previously enrolled agent failed against recreated VoxCluster (exit ${SURVIVE_RC}): $(printf '%s' "${SURVIVE_OUT}" | head -c 300)"
fi

log "16. Testing lost CA Secret protection (#73): deleting ${CLUSTER}-ca-tls refuses to generate a second CA and restoring it heals the cluster"
CA_BACKUP=$(mktemp)
kubectl -n "${NAMESPACE}" get secret "${CLUSTER}-ca-tls" -o json | jq 'del(.metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp, .metadata.managedFields)' > "${CA_BACKUP}"
SRV_UID_BEFORE_LOSS=$(kubectl -n "${NAMESPACE}" get pod -l "app.kubernetes.io/instance=${CLUSTER},app.kubernetes.io/component=server" -o jsonpath='{.items[0].metadata.uid}')

kubectl -n "${NAMESPACE}" delete secret "${CLUSTER}-ca-tls" >/dev/null
kubectl -n "${NAMESPACE}" annotate vc "${CLUSTER}" "voxkube.io/sync-now=lost-ca-$(date +%s)" --overwrite >/dev/null

if wait_for "VoxCluster Ready=False naming ${CLUSTER}-ca-data PVC" 60 "kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].message}' | grep -qF '${CLUSTER}-ca-data'"; then
  pass "VoxCluster Ready=False with instructions naming PVC ${CLUSTER}-ca-data"
fi
sleep 8
if kubectl -n "${NAMESPACE}" get secret "${CLUSTER}-ca-tls" >/dev/null 2>&1; then
  fail "Operator unexpectedly generated a new ${CLUSTER}-ca-tls Secret while ${CLUSTER}-ca-data PVC existed!"
else
  pass "Operator refused to generate a replacement ${CLUSTER}-ca-tls Secret"
fi
SRV_UID_DURING_LOSS=$(kubectl -n "${NAMESPACE}" get pod -l "app.kubernetes.io/instance=${CLUSTER},app.kubernetes.io/component=server" -o jsonpath='{.items[0].metadata.uid}')
assert_eq "Compilers did NOT roll while ${CLUSTER}-ca-tls was missing" "${SRV_UID_DURING_LOSS}" "${SRV_UID_BEFORE_LOSS}"

# Restore backed-up CA Secret and verify cluster recovers and enrolled agent still runs
kubectl apply -f "${CA_BACKUP}" >/dev/null
rm -f "${CA_BACKUP}"
kubectl -n "${NAMESPACE}" annotate vc "${CLUSTER}" "voxkube.io/sync-now=restore-ca-$(date +%s)" --overwrite >/dev/null
if wait_for "VoxCluster recovered to Phase=Running after restoring ${CLUSTER}-ca-tls" 90 "[ \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.phase}')\" = 'Running' ]"; then
  pass "VoxCluster recovered to Phase=Running after restoring ${CLUSTER}-ca-tls"
fi
CA_FP_RESTORED=$(kubectl -n "${NAMESPACE}" get secret "${CLUSTER}-ca-tls" -o jsonpath='{.data.ca\.crt}' | base64 -d | openssl x509 -fingerprint -sha256 -noout)
assert_eq "Restored CA certificate fingerprint matches original" "${CA_FP_RESTORED}" "${CA_FP_BEFORE}"

RESTORE_RC=0
RESTORE_OUT=$(docker exec "${SURVIVE_CONTAINER}" /opt/puppetlabs/bin/puppet agent -t 2>&1) || RESTORE_RC=$?
if [ "${RESTORE_RC}" -eq 0 ] || [ "${RESTORE_RC}" -eq 2 ]; then
  pass "Enrolled agent psk-ok.e2e.local ran cleanly after CA Secret restore without re-enrolling (exit ${RESTORE_RC})"
else
  fail "Enrolled agent failed after CA Secret restore (exit ${RESTORE_RC}): $(printf '%s' "${RESTORE_OUT}" | head -c 300)"
fi

# Clean up external Docker containers
docker rm -f "${AGENT_CONTAINER}" "${SURVIVE_CONTAINER}" >/dev/null 2>&1 || true

printf '\n============================================================\n'
printf '  E2E SUMMARY: %d passed, %d failed\n' "${PASS}" "${FAIL}"
printf '============================================================\n'
if [ "${FAIL}" -gt 0 ]; then
  printf 'Failures:\n'
  for f in "${FAILURES[@]}"; do
    printf '  - %s\n' "$f"
  done
  exit 1
fi
