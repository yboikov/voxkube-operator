# VoxKube operator

VoxKube runs your Puppet infrastructure on Kubernetes and OpenShift with [OpenVox](https://voxpupuli.org/openvox/), the
community-maintained open-source fork of Puppet. You describe the Puppet server and its machines in YAML; the operator
builds and runs everything.

| Resource | What it does |
|---|---|
| `VoxCluster` | The Puppet server: CA, compilers, OpenVox DB, and Puppet code from Git (GitHub App, SSH key or HTTPS token) |
| `VoxNode` | One managed machine: signs its certificate, sets its role and classes, and retires it cleanly |
| `VoxDiscovery` | Publishes machines from OpenVox DB as Prometheus scrape targets |

- All pods run under OpenShift's default `restricted-v2` SCC, without root or fixed UIDs. OpenShift Routes are built in.
- Kubernetes Secrets reach Puppet through Hiera as `Sensitive` values.
- No Docker Hub images are needed at runtime. Images are `linux/amd64` only.
- The API is `v1alpha1`: minor releases may contain breaking changes, listed in the
  [changelog](https://github.com/yboikov/voxkube-operator/blob/main/CHANGELOG.md).

## Install

```bash
helm upgrade --install voxkube-operator oci://ghcr.io/yboikov/charts/voxkube-operator \
  --namespace openvox --create-namespace
```

Then create a Puppet server:

```yaml
apiVersion: voxkube.io/v1alpha1
kind: VoxCluster
metadata:
  name: production
  namespace: openvox
spec:
  code:
    mode: pvc # small demo environment; use "git" for your control repo
  server:
    replicas: 2
  database:
    enabled: true
    postgres:
      mode: builtin # ephemeral, for demos only; use "external" in production
  networking:
    server:
      externalHostname: puppet.example.com
    ca:
      externalHostname: puppet-ca.example.com
```

`kubectl -n openvox get voxclusters` shows `Running` when it's ready. The
[quickstart](https://github.com/yboikov/voxkube-operator#5-minute-quickstart) continues with enrolling a machine.

cert-manager and the Prometheus Operator are optional, for features that use them.

## Upgrade

Helm doesn't update CRDs. Apply the ones of the new release **before** upgrading the operator:

```bash
VERSION=X.Y.Z # the new chart version
kubectl apply --server-side --force-conflicts \
  -f "https://github.com/yboikov/voxkube-operator/releases/download/v${VERSION}/voxkube-crds.yaml"
helm upgrade voxkube-operator oci://ghcr.io/yboikov/charts/voxkube-operator --version "${VERSION}" -n openvox --reset-then-reuse-values
```

Argo CD applies the chart's CRDs on every sync; use `ServerSideApply=true`. Uninstalling the chart keeps the CRDs.

## Main values

| Value | Default | Description |
|---|---|---|
| `replicaCount` | `1` | Operator replicas; leader election is on by default |
| `image.repository`, `image.tag`, `image.digest` | this release | Operator image |
| `imagePullSecrets` | `[]` | Pull secrets for the operator image |
| `scope.mode` | `cluster` | `namespace` limits the operator to one namespace, `scope.watchNamespace` |
| `resources` | 10m / 128Mi, limits 500m / 256Mi | Operator resources |
| `metrics.enabled`, `metrics.port` | `true`, `8080` | Prometheus metrics endpoint |
| `metrics.nodeLabels` | `[alerts]` | `monitoring.voxkube.io/<name>` VoxNode labels copied onto the node metrics |
| `cluster.enabled` | `false` | Also create a `VoxCluster` from `cluster.*` |

All values are in [`values.yaml`](https://github.com/yboikov/voxkube-operator/blob/main/charts/voxkube-operator/values.yaml).
The chart creates no `ServiceMonitor` or alert rules; the documentation has examples.

## Links

[Website and API explorer](https://voxkube.io/) ·
[Documentation](https://github.com/yboikov/voxkube-operator#readme) ·
[Report a problem](https://github.com/yboikov/voxkube-operator/issues) ·
[Security policy](https://github.com/yboikov/voxkube-operator/security/policy)
