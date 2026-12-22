#!/usr/bin/env bash
# Tests an in-place operator upgrade from FROM_VERSION -> TO_VERSION on a live cluster
# with an enrolled external openvox-agent container.
#
# Usage:
#   FROM_VERSION=0.3.0 TO_VERSION=0.3.1 bash hack/e2e/03-test-upgrade.sh
set -euo pipefail

export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

DIR="$(cd "$(dirname "$0")" && pwd)"
NAMESPACE="${NAMESPACE:-openvox}"
CLUSTER="${CLUSTER:-e2e-upg}"
FROM_VERSION="${FROM_VERSION:-0.3.1}"
TO_VERSION="${TO_VERSION:-0.3.2-rc.1}"
EXPECT_NO_ROLLOUT="${EXPECT_NO_ROLLOUT:-false}"
AGENT_CONTAINER="voxkube-e2e-agent-upg"
AGENT_CERTNAME="upgrade01.e2e.local"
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

cleanup() {
  docker rm -f "${AGENT_CONTAINER}" >/dev/null 2>&1 || true
  kubectl -n "${NAMESPACE}" delete voxdiscovery --all --ignore-not-found --timeout=30s >/dev/null 2>&1 || true
  kubectl -n "${NAMESPACE}" delete voxcluster "${CLUSTER}" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  for vn in $(kubectl -n "${NAMESPACE}" get voxnode -o name 2>/dev/null || true); do
    kubectl -n "${NAMESPACE}" annotate "${vn}" voxkube.io/skip-cleanup=true --overwrite >/dev/null 2>&1 || true
  done
  kubectl -n "${NAMESPACE}" delete voxnode --all --ignore-not-found --timeout=30s >/dev/null 2>&1 || true
  kubectl -n "${NAMESPACE}" delete pvc "${CLUSTER}-ca-data" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "${NAMESPACE}" delete secret "${CLUSTER}-ca-tls" --ignore-not-found >/dev/null 2>&1 || true
  wait_for "old upgrade cluster pods removed" 60 "[ -z \"\$(kubectl -n ${NAMESPACE} get pods -l app.kubernetes.io/instance=${CLUSTER} -o name 2>/dev/null)\" ]" || true
}

log "0. Resetting any previous upgrade test state"
cleanup

log "1. Installing baseline release voxkube-operator ${FROM_VERSION}"
VOXKUBE_VERSION="${FROM_VERSION}" NAMESPACE="${NAMESPACE}" bash "${DIR}/01-install-operator.sh"
pass "Installed baseline voxkube-operator ${FROM_VERSION}"

log "2. Creating live VoxCluster '${CLUSTER}' and enrolling external agent on ${FROM_VERSION}"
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
    replicas: 1
    maxActiveInstances: 1
    javaArgs: "-Xms512m -Xmx512m"
    securityContext:
      runAsUser: 1000720000
      runAsGroup: 0
  database:
    enabled: true
    javaArgs: "-Xms256m -Xmx512m"
    postgres:
      mode: builtin
  networking:
    server:
      externalHostname: puppet-upg.e2e.local
      serviceType: NodePort
    ca:
      externalHostname: puppet-upg-ca.e2e.local
      serviceType: NodePort
EOF

if wait_for "Baseline VoxCluster Phase=Running" 300 "[ \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.phase}')\" = 'Running' ]"; then
  pass "Baseline VoxCluster reached Phase=Running on ${FROM_VERSION}"
fi

SRV_EXT_URL=$(kubectl -n "${NAMESPACE}" get vc "${CLUSTER}" -o jsonpath='{.status.serverExternalURL}')
CA_EXT_URL=$(kubectl -n "${NAMESPACE}" get vc "${CLUSTER}" -o jsonpath='{.status.caExternalURL}')
SRV_PORT="${SRV_EXT_URL##*:}"
CA_PORT="${CA_EXT_URL##*:}"

docker run -d --name "${AGENT_CONTAINER}" \
  --add-host "puppet-upg.e2e.local:${VPS_IP}" \
  --add-host "puppet-upg-ca.e2e.local:${VPS_IP}" \
  voxkube-e2e-agent:el9 sleep infinity >/dev/null

docker exec "${AGENT_CONTAINER}" sh -eu -c "
mkdir -p /etc/puppetlabs/puppet
cat <<'CONF' > /etc/puppetlabs/puppet/puppet.conf
[main]
certname = ${AGENT_CERTNAME}
server = puppet-upg.e2e.local
serverport = ${SRV_PORT}
ca_server = puppet-upg-ca.e2e.local
ca_port = ${CA_PORT}
environment = production
CONF
/opt/puppetlabs/bin/puppet ssl submit_request
"
kubectl -n "${NAMESPACE}" annotate vc "${CLUSTER}" "voxkube.io/sync-now=$(date +%s)" --overwrite >/dev/null
wait_for "auto-created VoxNode ${AGENT_CERTNAME}" 90 "kubectl -n ${NAMESPACE} get vn ${AGENT_CERTNAME}"
kubectl -n "${NAMESPACE}" patch vn "${AGENT_CERTNAME}" --type=merge -p '{"spec":{"state":"Active","classification":{"role":"webserver"}}}' >/dev/null
wait_for "VoxNode CSR signed" 90 "[ \"\$(kubectl -n ${NAMESPACE} get vn ${AGENT_CERTNAME} -o jsonpath='{.status.certificateSigned}')\" = 'true' ]"

PRE_RC=0
docker exec "${AGENT_CONTAINER}" /opt/puppetlabs/bin/puppet agent -t >/dev/null 2>&1 || PRE_RC=$?
if [ "${PRE_RC}" -eq 0 ] || [ "${PRE_RC}" -eq 2 ]; then
  pass "Pre-upgrade agent run succeeded on ${FROM_VERSION} (exit ${PRE_RC})"
else
  fail "Pre-upgrade agent run failed on ${FROM_VERSION} (exit ${PRE_RC})"
fi
if wait_for "VoxNode Phase=Active pre-upgrade" 90 "[ \"\$(kubectl -n ${NAMESPACE} get vn ${AGENT_CERTNAME} -o jsonpath='{.status.phase}')\" = 'Active' ]"; then
  pass "VoxNode reached Phase=Active on ${FROM_VERSION}"
fi

CA_FP_BEFORE=$(kubectl -n "${NAMESPACE}" get secret "${CLUSTER}-ca-tls" -o jsonpath='{.data.ca\.crt}' | base64 -d | openssl x509 -fingerprint -sha256 -noout)
SRV_UID_BEFORE=$(kubectl -n "${NAMESPACE}" get pod -l "app.kubernetes.io/instance=${CLUSTER},app.kubernetes.io/component=server" -o jsonpath='{.items[0].metadata.uid}')

log "3. Upgrading CRDs + voxkube-operator in place: ${FROM_VERSION} -> ${TO_VERSION}"
VOXKUBE_VERSION="${TO_VERSION}" NAMESPACE="${NAMESPACE}" CRD_FILE="${TO_CRD_FILE:-}" CHART_REF="${TO_CHART_REF:-}" bash "${DIR}/01-install-operator.sh"
pass "Upgraded CRDs and voxkube-operator to ${TO_VERSION}"

# Trigger a reconcile and wait for any intentional upgrade rollouts (CA, DB, compilers) to finish cleanly
kubectl -n "${NAMESPACE}" annotate vc "${CLUSTER}" "voxkube.io/sync-now=post-upg-$(date +%s)" --overwrite >/dev/null
sleep 10
kubectl -n "${NAMESPACE}" rollout status "statefulset/${CLUSTER}-ca" --timeout=240s
kubectl -n "${NAMESPACE}" rollout status "deployment/${CLUSTER}-db" --timeout=240s
kubectl -n "${NAMESPACE}" rollout status "deployment/${CLUSTER}-server" --timeout=240s
pass "CA, OpenVox DB, and Compiler workloads healthy after upgrade"

if wait_for "VoxCluster Phase=Running after upgrade" 60 "[ \"\$(kubectl -n ${NAMESPACE} get vc ${CLUSTER} -o jsonpath='{.status.phase}')\" = 'Running' ]"; then
  pass "VoxCluster stays Phase=Running after upgrade"
fi

CA_FP_AFTER=$(kubectl -n "${NAMESPACE}" get secret "${CLUSTER}-ca-tls" -o jsonpath='{.data.ca\.crt}' | base64 -d | openssl x509 -fingerprint -sha256 -noout)
assert_eq "CA certificate unchanged across operator upgrade" "${CA_FP_AFTER}" "${CA_FP_BEFORE}"

if [ "${EXPECT_NO_ROLLOUT}" = "true" ]; then
  SRV_UID_AFTER=$(kubectl -n "${NAMESPACE}" get pod -l "app.kubernetes.io/instance=${CLUSTER},app.kubernetes.io/component=server" -o jsonpath='{.items[0].metadata.uid}')
  assert_eq "Compiler pod NOT restarted by upgrade" "${SRV_UID_AFTER}" "${SRV_UID_BEFORE}"
fi

# Existing agent must keep running cleanly without re-enrolling
POST_RC=0
POST_OUT=$(docker exec "${AGENT_CONTAINER}" /opt/puppetlabs/bin/puppet agent -t 2>&1) || POST_RC=$?
if [ "${POST_RC}" -eq 0 ] || [ "${POST_RC}" -eq 2 ]; then
  pass "Post-upgrade agent run succeeded without re-enrolling (exit ${POST_RC})"
else
  fail "Post-upgrade agent run failed (exit ${POST_RC}): $(printf '%s' "${POST_OUT}" | head -c 300)"
fi

# Verify operator logs contain no errors/panics after upgrade
OP_ERRORS=$(kubectl -n "${NAMESPACE}" logs deployment/voxkube-operator | grep -E '"level":"error"|panic' || true)
if [ -z "${OP_ERRORS}" ]; then
  pass "Upgraded operator logs contain zero error/panic entries"
else
  fail "Upgraded operator logged errors: $(printf '%s' "${OP_ERRORS}" | head -c 300)"
fi

cleanup

printf '\n============================================================\n'
printf '  UPGRADE E2E (%s -> %s): %d passed, %d failed\n' "${FROM_VERSION}" "${TO_VERSION}" "${PASS}" "${FAIL}"
printf '============================================================\n'
if [ "${FAIL}" -gt 0 ]; then
  printf 'Failures:\n'
  for f in "${FAILURES[@]}"; do
    printf '  - %s\n' "$f"
  done
  exit 1
fi
