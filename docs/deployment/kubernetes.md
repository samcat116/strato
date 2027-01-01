# Kubernetes Deployment

The Helm chart at
[`deploy/helm/strato-control-plane/`](https://github.com/samcat116/strato/tree/main/deploy/helm/strato-control-plane)
deploys the control plane, the web frontend, PostgreSQL, Valkey, the SPIRE
identity stack, and the key service. This page covers installing it, exposing
it through the Gateway API, production values, and upgrades and rollback.

A bare `helm install` generates strong random credentials; there are no default
passwords to change.

## Install

```bash
git clone https://github.com/samcat116/strato.git
cd strato/deploy/helm/strato-control-plane
helm dependency build
helm install strato . \
  --set image.repository=ghcr.io/samcat116/strato-control-plane \
  --set frontend.image.repository=ghcr.io/samcat116/strato-frontend \
  --set image.tag=main --set frontend.image.tag=main
```

The chart defaults to local image names. The overrides above select the
published images. Pin matching immutable tags (a release such as `v0.1.5`, or
`main-<sha>`) in your production values file. For local builds, make both
images available to every eligible node instead.

For local browser access, forward the frontend service:

```bash
kubectl port-forward service/strato-strato-control-plane-frontend 8080:3000
```

Visit `http://localhost:8080`, which matches the default WebAuthn origin.
Forwarding the control-plane service exposes the API only. This setup does not
expose the agent mTLS or SPIRE endpoints; configure the
[Gateway](#production-configuration) before you enroll hypervisors. Continue
with [first login](../guide/getting-started.md#first-login) and the
[first VM checklist](../guide/getting-started.md#create-your-first-vm).

What to know before production:

- **Database.** The bundled PostgreSQL is one instance of the official
  `postgres` image, without replication or scheduled backups. To run the
  database elsewhere, set `postgresql.enabled=false` and `externalDatabase.*`.
- **Migrations.** Every control-plane pod applies pending database migrations
  before it serves. A PostgreSQL advisory lock serializes concurrent replicas.
  A migration failure leaves the new pod unready and appears in its logs.
- **Time synchronization.** Every node that can run a control-plane pod needs
  NTP or an equivalent. Strato measures each replica against PostgreSQL, warns
  beyond 1 second, and refuses destructive maintenance beyond 30 seconds. Alert
  on `control_plane_clock_offset_seconds`.

## Generated credentials

On first install the chart creates the `<release>-strato-credentials` secret
with:

| Key | Used by |
|---|---|
| `db-password` | PostgreSQL and the control plane |
| `postgres-admin-password` | PostgreSQL superuser |
| `dns-export-token` | The control plane and the DNS exporter, with `outsideDNS.enabled` |

The same values are reused on every upgrade, and the secret is kept on
`helm uninstall` so a reinstall keeps matching a retained database volume.

Retrieve values:

```bash
kubectl get secret strato-strato-credentials \
  -o jsonpath='{.data.db-password}' | base64 -d
```

To supply your own, set `postgresql.auth.password` or
`postgresql.auth.postgresPassword`. Explicit values win and are stored in the
same secret, so every consumer stays in sync.

## Production configuration

External exposure goes through the **Gateway API** (Envoy Gateway). One
LoadBalancer on `:443` carries the web UI and API, agent mTLS, and SPIRE node
attestation, routed by SNI. TLS for the web host terminates at the Gateway. The
agent and SPIRE hosts pass through untouched, because agent mTLS is end-to-end:
an edge that terminated it would strip the client certificate (the SVID), and
the control plane would reject every agent.

```yaml
# my-values.yaml
gateway:
  enabled: true
  # The conventional split: your infrastructure owns the Gateway (e.g. an
  # Argo app deploying Envoy Gateway) and the chart attaches its routes to it
  # (create: false, the default). Set create: true to have the chart render
  # the Gateway itself:
  create: true
  gatewayClassName: eg          # Envoy Gateway's default GatewayClass
  tls:
    certManager:
      enabled: true             # issue the web-host cert via the Gateway shim
      issuerRef:
        name: letsencrypt-prod
        kind: ClusterIssuer

strato:
  # Reachable by hypervisor hosts; derives the SNI hostnames below and is
  # embedded in agent join commands.
  externalHostname: strato.example.com
  webauthn:
    relyingPartyId: strato.example.com
    relyingPartyOrigin: https://strato.example.com
```

```bash
helm install strato . -f my-values.yaml
```

The install notes print the resulting URL — `https://strato.example.com`,
TLS terminated at the Gateway on `:443`.

Three SNI hosts share that one listener. Leave `gateway.hostnames.*` empty
and they derive from `strato.externalHostname`:

| SNI host | Gateway route | Terminates where | Backend |
| --- | --- | --- | --- |
| `<host>` | `HTTPRoute` | at the Gateway | control plane / frontend (web UI and JSON API) |
| `agents.<host>` | `TLSRoute` passthrough | at the Envoy sidecar (sees the SVID) | control-plane `agent-mtls` `:8443` |
| `spire.<host>` | `TLSRoute` passthrough | at the SPIRE server | SPIRE node API `:8081` |

A node therefore connects to `wss://agents.<host>/agent/ws` and attests against
`spire.<host>:443`, so it needs outbound port 443 only. The chart points
`EXTERNAL_HOSTNAME` at `agents.<host>`, so the bootstrap command that the UI
hands you already targets the passthrough listener.

- The chart uses `TLSRoute` `gateway.networking.k8s.io/v1` when the cluster
  serves it and `v1alpha2` otherwise. Tools that render without asking the
  cluster, such as `helm template`, need
  `--api-versions gateway.networking.k8s.io/v1/TLSRoute` to get `v1`.
- Deploying Envoy Gateway, and DNS for the three hosts, are outside the chart.
  external-dns needs `--source=gateway-httproute` and
  `--source=gateway-tlsroute`.

WebAuthn requires the origin to match the URL users visit exactly, and HTTPS for
anything other than `localhost`. With `gateway.enabled` the chart derives the
WebAuthn settings from the web host; setting them explicitly is recommended.
See [WebAuthn hostname requirements](./overview.md#webauthn-hostname-requirements).

To provision users yourself, add `strato.selfRegistrationEnabled: false`. The
first account can still be created. See
[Self-registration](./overview.md#self-registration).

### Image storage: use S3 in production

`strato.imageStorage` decides where uploaded image bytes (disks, kernels, rootfs
artifacts) live. The default `filesystem` backend writes into the container's
ephemeral filesystem: the chart mounts no volume for images, so uploads are
lost when the pod restarts, and each of several replicas holds a different,
partial set. It exists only so that a single-replica install starts.

Use the `s3` backend in production. Any S3 API implementation works (MinIO,
Garage, Ceph RGW, R2, or AWS); none is bundled:

```yaml
strato:
  imageStorage:
    backend: s3
    s3:
      bucket: strato-images
      endpoint: http://minio.storage.svc:9000  # empty for AWS S3
      existingSecret: strato-s3-credentials    # or leave keys empty for
                                               # IRSA / workload identity
```

### Other production values

| Value | What it does |
| --- | --- |
| `externalDatabase.*` | Use an external PostgreSQL (`postgresql.enabled: false`). `existingSecret` reads the password from a Secret you provide. `strato.database.tls` defaults to `require` for external databases. |
| `externalValkey.*` | Use an external Valkey (`valkey.enabled: false`). Valkey is required either way. |
| `replicaCount`, `autoscaling.*` | More than one control-plane replica. Use S3 image storage with it. |
| `podDisruptionBudget.*` | Off by default. It does not turn an upgrade into a rolling one; see [Upgrades](#upgrades). |
| `networkPolicy.*` | On by default; `ingress` and `egress` add rules of your own. |
| `resources`, `terminationDrain.*`, the probes | See [Health checks](./health-checks.md#kubernetes). |
| `strato.secretEncryption.*` | The key that encrypts stored secrets; see below. |

Every value is documented inline in
[`values.yaml`](https://github.com/samcat116/strato/blob/main/deploy/helm/strato-control-plane/values.yaml).

### Stored-secret encryption key

`strato.secretEncryption.existingSecret` names a Secret whose `key` entry
(`encryption-key` by default) holds the primary 32-byte key
(`openssl rand -hex 32`) that encrypts recoverable stored secrets at rest.
During a rotation, `previousKeysKey` names an entry in the same Secret with
comma-separated decrypt-only keys.

A change to the Secret does not change the pod template, so restart the
control-plane rollout yourself after every step, and let it finish:

1. Add the future key as a previous key and keep the old primary. Restart.
2. Make the future key the primary and keep the old key as a previous key.
   Restart.
3. Restart once more with the same configuration. In the logs, all four
   `Stored secret sealing summary` entries must report `rewrapped=0` and
   `unopenable=0`.
4. Remove the old key. Restart.

Do not create or rotate stored secrets while replicas of different versions are
running. [Docker Compose](./docker-compose.md#rotating-the-stored-secret-encryption-key)
describes the same rotation and what `/health/ready` reports when a key is
missing.

### Separating session storage from coordination

The bundled Valkey backs two stores with opposite failure contracts.
Coordination (agent presence, sweep locks, scheduler reservations) is fail-open.
Session storage is not: losing it signs every user out. Sharing one instance
lets the store that may fail take down the one that must not; see
[Splitting session storage](./docker-compose.md#splitting-session-storage).

`sessionValkey` points session storage at its own endpoint. With `host` empty
(the default), sessions share the coordination instance.

```yaml
sessionValkey:
  host: sessions-valkey-master.sessions.svc.cluster.local
  port: 6379
  password: <session-valkey-password>
  database: 0
```

The chart bundles only one Valkey, so this block names an endpoint that you
provide. The fields are all-or-nothing: `host` does not inherit the port or
password from `externalValkey`. Pointing `host` at the coordination server with
a different `database` separates the keyspaces on one instance.

### Key service

The chart runs an OpenBao server that keeps the keys behind VM and sandbox
certificates. Copy its unseal key somewhere safe after the first install:

```bash
kubectl get secret <release>-strato-control-plane-key-service \
  -o jsonpath='{.data.unseal-key}' | base64 -d
```

If you deploy with Argo CD or `helm template`, set `keyService.existingSecret`,
or every render brings a new unseal key that can't open the volume.
[Key service](./key-service.md) covers this, using your own OpenBao, and
backups.

### Resolving names from outside

`outsideDNS` runs a CoreDNS that answers clients on your own network for the DNS
zones a system administrator has turned on. Clients are given the VMs' private
addresses, so they also need a route to those subnets.
[Resolving names from outside](./outside-dns.md) covers the client side.

```yaml
outsideDNS:
  enabled: true
  # Required: who may ask. Everyone else is refused.
  allowedClients: ["192.0.2.0/24", "2001:db8:14::/64"]
  # Optional: secondary DNS servers that may copy the zones.
  transferTo: ["192.0.2.53"]
  service:
    annotations:
      metallb.io/loadBalancerIPs: 192.0.2.10
```

- The Service is a `LoadBalancer` with UDP and TCP port 53. The allowlist decides
  on each client's own address, so the load balancer has to keep it. The chart
  sets `externalTrafficPolicy: Local` for that. A load balancer that proxies
  connections hides the address, and clients are refused.
- Two replicas run on different nodes when they can. A new pod waits for the
  control plane before it starts to answer. A running pod keeps answering while
  the control plane is down.
- The control plane and the exporter share a generated token in the
  `<release>-strato-credentials` Secret. Turning this on restarts the control
  plane.
- A notice of a change comes from a node's or pod's address, which a secondary
  may not accept. It then picks up the change at its next refresh, within 5
  minutes.

## Workload identity (SPIRE)

The chart always deploys a SPIRE server (StatefulSet), a spire-agent DaemonSet,
and an Envoy mTLS sidecar next to the control plane. Agents authenticate only
with SPIRE-issued SVIDs, so the chart refuses to render with
`spire.enabled=false`.

Two pieces make the control plane a member of its own trust domain:

- A post-install and post-upgrade **entry bootstrap Job** creates the
  registration entries that the chart's own pods need: a node alias covering
  every `k8s_psat`-attested agent, the control-plane container's `admin = true`
  entry, and the Envoy sidecar's server-certificate entry. It runs the
  `spire-server` CLI inside the server pod through `kubectl exec`. Toggle it
  with `spire.entryBootstrap.enabled`.
- The control-plane container mounts the node's **SPIFFE Workload API socket**
  (`spire.controlPlane.workloadApi`) and uses its own SVID to reach the SPIRE
  server's admin API over mTLS. Agent enrollment (join tokens, entry
  revocation) and the Workload Registrations page depend on it. The plaintext admin
  socket never crosses the network.

::: warning Envoy v1.39.0 or newer
The mTLS listener prefers `X25519MLKEM768`, a hybrid post-quantum key exchange
that keeps recorded handshakes confidential against a future quantum attacker.
It needs **Envoy v1.39.0 or newer**, which the chart pins.

If you set `spire.envoy.image.tag` to something older, the sidecar refuses to
start with `Failed to initialize ECDH curves` and every agent loses its
connection. Drop the group in that case:

```yaml
spire:
  envoy:
    tlsParams:
      ecdhCurves: [X25519, P-256]
```

Agents need no configuration either way: they offer the group and fall back to
X25519 when the listener lacks it.
:::

### Post-quantum key exchange at the Gateway

Agent and SPIRE traffic passes through the Gateway untouched, but the web host's
TLS ends there, so the Gateway decides its key exchange. Envoy Gateway 1.10
ships Envoy 1.40, which uses `X25519MLKEM768` by default. Envoy Gateway 1.9
ships Envoy 1.39, which knows the group but does not use it until you name it:

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: ClientTrafficPolicy
metadata:
  name: strato-web-tls
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: strato-strato-control-plane   # your Gateway's name
      sectionName: web-https              # gateway.listeners.web
  tls:
    ecdhCurves: [X25519MLKEM768, X25519, P-256]
```

For an external Postgres, and for a command that checks any endpoint, see
[Docker Compose](./docker-compose.md#post-quantum-key-exchange-on-the-other-connections).
The Postgres advice is the same on Kubernetes.

## Agent connection budgets

Each Envoy sidecar forwards HTTP/1.1 to one control plane on loopback.
It reserves a separate pool for `/agent/ws` and `/agent/desired-state`.
Each connected agent normally occupies **two** upstream connections and
requests. Both routes keep their zero route timeout and the poll's 45-second
hold fits under the five-minute stream idle timeout. Other agent calls,
downloads and proxied health checks share the general pool. Parked polls
cannot exhaust its slots, but downloads can still compete with probes.
Bound simultaneous transfers and measure probe latency under load.

Set positive integers under `spire.envoy.circuitBreakers` per sidecar.
The [Compose settings](./docker-compose.md#agent-connection-budgets) use the same defaults.

| Pool | maxConnections | maxRequests | maxPendingRequests |
| --- | ---: | ---: | ---: |
| `persistent` | 2048 | 2048 | 512 |
| `general` | 1024 | 1024 | 256 |

These are planning assumptions, **not measured capacity**.

- Size for the busiest survivor. Persistent sockets stay on their original
  replica until they reconnect. With 1,500 agents on three replicas, losing
  one leaves an average of 750 on each survivor. Allow 10% skew and 20%
  reconnect overlap. That gives `2 × 750 × 1.1 × 1.2 = 1980` active slots.
  Leave room for idle connections and worker imbalance. Replace these factors
  with measured peaks. Two replicas at 500 each would exceed this model after
  one loss. A single Compose instance has no failover.
- Pending slots cover requests waiting for a connection, including setup.
  The persistent queue allows one reconnect wave of 250 displaced agents
  per survivor (500 streams) plus 12. The general queue allows a quarter of
  its active budget to wait. Neither queue adds serving capacity. Check for
  overflow on synchronized reconnects and limit bursts at the source.
- For 3,072 upstream sockets and one downstream socket per active or pending
  stream, plan for 6,912 Envoy descriptors before idle clients, telemetry,
  SDS, listeners and files. Start testing with at least 8,192 open files
  for Envoy and 4,096 for the control plane (3,072 accepted sockets plus
  database, storage and other clients). Check both processes' actual limits
  and peaks. Breakers do not cap downstream connections or guarantee hard
  descriptor bounds.
- Budget memory separately per process. Measure idle RSS plus incremental
  bytes per active and pending stream, TLS handshakes, transfer buffers and
  application work, then add safety margin. For example, at an assumed
  32 KiB per active stream and 8 KiB per pending request, Envoy needs 102 MiB
  above baseline before bursts. The chart's 128 MiB limit may be insufficient.
  At 32 KiB per accepted request the control plane would need another 96 MiB
  above its baseline. Measure cgroup peaks including socket memory and adjust
  requests and limits before admitting that load.
- With `L` event loops, budget `L × max(2, ceil(strato.database.poolSize / L))`
  PostgreSQL connections per process. Count all simultaneously running
  processes including any rollout overlap. At four loops and pool size 16,
  four processes use up to 64 of the bundled 100, leaving 36 for SPIRE,
  migrations, reserved slots and operators. At twelve loops they use 96.
  Check actual loops and available slots before scaling. The chart uses
  Recreate, so upgrades interrupt all sockets. Plan for a cold reconnect
  and restart pods during maintenance to apply static Envoy config changes.

For [#2262](https://github.com/samcat116/strato/issues/2262), sample both
`cluster.agent_persistent` and `cluster.control_plane_local` (Compose uses
`control_plane_upstream` for the latter) on every replica before and during
replica loss. Track `upstream_cx_active`, `upstream_rq_active`,
`upstream_rq_pending_active` and deltas of `upstream_cx_overflow`,
`upstream_rq_pending_overflow` and `upstream_rq_active_overflow`. Require
zero overflow, no lost work or false offline transitions. Record probe p95,
reconnect time, database waits, API acceptance and convergence separately.

## Upgrades

The control-plane Deployment uses the `Recreate` strategy, because two
control-plane versions must never serve the same database together. Kubernetes
terminates every old pod, which closes its database sessions, before it creates
the new set. Expect a brief API and agent-channel outage while the old pods
drain and the new pods boot. PostgreSQL keeps all durable state, and agents
reconnect and converge once the new pods are ready.

- `Recreate` covers only the pods of this Deployment. Before an upgrade, stop
  any blue/green Deployment, second Helm release, one-off command, or manually
  started control-plane process that shares the database.
- A PodDisruptionBudget does not turn the replacement into a rolling one.
- The probes and the `preStop` drain delay still give in-flight requests and
  agent connections the configured shutdown budget. See
  [Health checks](./health-checks.md) for what each probe promises and which
  settings to raise for a slow database or Gateway.
- Take a [backup](#rolling-back-after-migrations) first: `helm rollback` does
  not undo a migration.

::: details Upgrading a release whose Deployment still uses RollingUpdate
Check with
`kubectl get deployment strato-strato-control-plane -o jsonpath='{.spec.strategy.type}'`.
If it prints `RollingUpdate`, record `Recreate` in a Helm revision of its own
before you change the image, so that old and new pods never overlap and a
rollback is non-overlapping too:

```bash
# 1. Apply the new chart without changing the running image.
helm upgrade strato . -f my-values.yaml \
  --set-string image.tag=<current-immutable-image-tag> --wait

# 2. Then change the image.
helm upgrade strato . -f my-values.yaml \
  --set-string image.tag=<new-image-tag> --wait
```

If you did not stage it this way, do not use `--atomic`. On failure, stop any
HPA that can rescale the Deployment, scale the control plane to zero, wait for
every new pod to terminate, and only then run `helm rollback`.
:::

### Moving off the Bitnami PostgreSQL image

A release whose bundled PostgreSQL still runs a Bitnami image moves to the
official image with an ordinary `helm upgrade` and keeps its data: the volume,
PostgreSQL major version, Debian release, and passwords stay the same.
PostgreSQL restarts once, so expect a short outage.

1. Make the current revision one that you can roll back to. It names an image
   that Bitnami has removed, so point it at Bitnami's archive while you are
   still on the old chart:

   ```bash
   helm upgrade strato <old-chart-directory> -f my-values.yaml \
     --set global.security.allowInsecureImages=true \
     --set postgresql.image.repository=bitnamilegacy/postgresql --wait
   ```

2. Take a backup, as described in
   [Rolling back after migrations](#rolling-back-after-migrations).
3. Upgrade to the current chart with `-f my-values.yaml`, without the two
   `--set` options above. Do not use `--reuse-values`: it keeps the old chart's
   defaults, including its image, and the chart refuses to render with them.

The chart reads only these `postgresql` values; remove any others:

- `enabled`, `image.repository`, `image.tag`, `image.pullPolicy`
- `auth.database`, `auth.username`, `auth.password`, `auth.postgresPassword`
- `primary.persistence.enabled`, `.size`, `.storageClass`
- `primary.resources`, `.nodeSelector`, `.affinity`, `.tolerations`,
  `.maxConnections`

Remove an override that points `postgresql.image` at a Bitnami image too. The
chart refuses it, because that image cannot run in its pod.

### Upgrading SPIRE

The chart pins the SPIRE version in `spire.image.tag`, for the server and for the
agent on each Kubernetes node. SPIRE supports upgrading its server one minor
version at a time. Hypervisor nodes stay enrolled and keep running their VMs.

1. Back up SPIRE's database. An older SPIRE refuses a database that a newer one
   has opened, so this is the only way back. With an external Postgres, dump the
   `spire` database there instead.

   ```bash
   (
     set -euo pipefail
     PGPASSWORD=$(kubectl get secret strato-strato-credentials \
       -o jsonpath='{.data.postgres-admin-password}' | base64 -d)
     in_postgres() {
       kubectl exec -i strato-postgresql-0 -c postgresql -- \
         env PGPASSWORD="$PGPASSWORD" "$@"
     }

     in_postgres pg_dump -Fc -U postgres spire > spire-before-upgrade.dump
     in_postgres pg_restore --file=/dev/null < spire-before-upgrade.dump
     echo "Backup is complete"
   )
   ```

2. Step through the versions after the one you run, with the **current** chart. From
   1.9.6 this takes about three minutes:

   ```bash
   for version in 1.10.4 1.11.3 1.12.6 1.13.6 1.14.9 1.15.5; do
     helm upgrade strato . -f my-values.yaml \
       --set-string spire.image.tag=$version --wait || break
   done
   helm upgrade strato . -f my-values.yaml --wait
   ```

   Use the current chart for every step. SPIRE runs as UID 1000 from 1.10 on,
   and can't read the keys that 1.9.6 wrote as root until this chart's init
   container has changed their owner.

3. [Upgrade `spire-agent` on each hypervisor node](./agents.md#upgrading-spire-agent).

A single `helm upgrade` to the current chart jumps straight to the pinned version.
SPIRE does not support that, but going from 1.9.6 to 1.16.1 this way worked when
we tested it.

To go back, restore the database and roll back to the revision that you ran
before. The signing keys stay on the server's volume:

```bash
(
  set -euo pipefail
  PGPASSWORD=$(kubectl get secret strato-strato-credentials \
    -o jsonpath='{.data.postgres-admin-password}' | base64 -d)
  in_postgres() {
    kubectl exec -i strato-postgresql-0 -c postgresql -- \
      env PGPASSWORD="$PGPASSWORD" "$@"
  }

  kubectl scale statefulset/strato-strato-control-plane-spire-server --replicas=0
  kubectl wait --for=delete --timeout=60s \
    pod/strato-strato-control-plane-spire-server-0

  in_postgres psql -v ON_ERROR_STOP=1 -U postgres \
    -c 'DROP DATABASE spire' -c 'CREATE DATABASE spire OWNER spire'
  in_postgres pg_restore --exit-on-error --no-owner --role=spire \
    -U postgres -d spire < spire-before-upgrade.dump

  helm rollback strato <previous-revision> --wait
)
```

If that also crosses a control-plane migration, restore Strato's database first,
as described below. A hypervisor node whose certificate was renewed after the
backup may need [new credentials](./agents.md#a-node-that-was-offline-too-long).

### Rolling back after migrations

`helm rollback` restores the old image, not the old database. A control plane
refuses to start on a database that a newer build has migrated, so rolling back
across a migration needs the backup taken before the upgrade. Changes made since
that backup are lost.

Before upgrading, note the current revision with `helm history strato`, then
take a backup and check that it is complete:

```bash
(
  set -euo pipefail
  PGPASSWORD=$(kubectl get secret strato-strato-credentials \
    -o jsonpath='{.data.db-password}' | base64 -d)
  in_postgres() {
    kubectl exec -i strato-postgresql-0 -c postgresql -- \
      env PGPASSWORD="$PGPASSWORD" "$@"
  }

  in_postgres pg_dump -Fc -U vapor_username vapor_database \
    > strato-before-upgrade.dump
  in_postgres pg_restore --file=/dev/null < strato-before-upgrade.dump
  echo "Backup is complete"
)
```

To go back, stop any HPA that can rescale the Deployment, then run this with the
revision you noted. It restores the backup into a new database and swaps the two
only if that succeeds. The first failure stops it, so `helm rollback` never runs
on a database that was not restored. Chart and image return together:

```bash
(
  set -euo pipefail
  PGPASSWORD=$(kubectl get secret strato-strato-credentials \
    -o jsonpath='{.data.postgres-admin-password}' | base64 -d)
  in_postgres() {
    kubectl exec -i strato-postgresql-0 -c postgresql -- \
      env PGPASSWORD="$PGPASSWORD" "$@"
  }

  in_postgres psql -v ON_ERROR_STOP=1 -U postgres \
    -c 'DROP DATABASE IF EXISTS vapor_database_restored' \
    -c 'CREATE DATABASE vapor_database_restored OWNER vapor_username'
  in_postgres pg_restore --exit-on-error --no-owner --role=vapor_username \
    -U postgres -d vapor_database_restored < strato-before-upgrade.dump

  kubectl scale deployment/strato-strato-control-plane --replicas=0
  kubectl wait --for=delete pod --timeout=120s \
    -l app.kubernetes.io/component=control-plane

  in_postgres psql -v ON_ERROR_STOP=1 -U postgres --single-transaction \
    -c 'ALTER DATABASE vapor_database RENAME TO vapor_database_upgraded' \
    -c 'ALTER DATABASE vapor_database_restored RENAME TO vapor_database'

  helm rollback strato <previous-revision> --wait
)
```

The upgraded data stays in `vapor_database_upgraded`. Drop that database once you
no longer need it, and before you use this procedure again.

If the new version is only failing to start and you have no backup, fix forward:
upgrading again to a build that supports the applied migrations recovers the
release. The backup does not cover the SPIRE database or uploaded images.

### Agent wire-version transitions

The control plane and its agents must agree on the workload wire version. A
release that changes it comes with a *bridge*: an update exchange that both
versions understand, so each side can move the other across.

To upgrade:

1. While versions still match, assign the target agent version to every agent
   with the usual [update action](./agents.md#updating-agents), including the
   sandbox acknowledgement. An agent that is ahead of its control plane waits,
   authenticated, in update-only mode.
2. Replace the control plane with the target release, as under
   [Upgrades](#upgrades). Agents that are still on the old version fetch their
   staged assignment through `GET /agent/update/v1`.
3. Finish within the assignment's health budget, and confirm that every agent
   registered at the target version before you treat workloads as reconciled.

An agent without an assignment, or whose artifact fails verification, needs an
operator: the control plane sends no workload state across a version mismatch.
An agent too old to have the bridge needs its binary installed by hand, and a
containerized agent needs a new image.

To roll back, stage the previous agent artifact while versions still match,
then replace the control plane with the matching older release. Each node keeps
its previous binary as `<binary>.prev`, and goes back to it by itself when an
update of the agent doesn't work. This does not make
the database schema roll back; see
[Rolling back after migrations](#rolling-back-after-migrations). The full
procedure is in
[Agent updates](../architecture/agent-updates.md#stable-bridge-exchange).

## Adding hypervisors

Agents run on hypervisor hardware outside the cluster. Set
`strato.externalHostname` so that generated bootstrap commands point at an
address your hypervisor hosts can reach, then follow
[Deploying agents](./agents.md).
