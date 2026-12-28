# Strato Control Plane Helm Chart

This chart deploys the Strato control plane, web frontend, PostgreSQL, Valkey,
the SPIRE identity stack, the Envoy agent-mTLS listener, the key service, and
optional telemetry and outside-DNS components.

Installation, configuration, upgrades, and rollback are documented in the
[Kubernetes deployment guide](../../../docs/deployment/kubernetes.md). Chart
checks are in [TESTING.md](TESTING.md).

## Quick start

```bash
helm dependency build deploy/helm/strato-control-plane
helm install strato deploy/helm/strato-control-plane
```

The chart defaults to local image names; the deployment guide shows the
overrides for the published images. Before you expose a release, configure the
public WebAuthn origin and the agent and SPIRE TLS-passthrough hostnames.

Every value is documented inline in [`values.yaml`](values.yaml). Render and
validate local changes with:

```bash
helm lint deploy/helm/strato-control-plane
helm template strato deploy/helm/strato-control-plane
```
