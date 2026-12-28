# Kubernetes Deployment

Strato's control plane ships as a Helm chart at
[`deploy/helm/strato-control-plane/`](https://github.com/samcat116/strato/tree/main/deploy/helm/strato-control-plane),
bundling PostgreSQL and Valkey. It is secure by default: a bare
`helm install` generates strong random credentials — there are no default
passwords to remember to change.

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
published images used by the Compose deployment; pin matching immutable tags
for reproducible installations and include those image values in your
production values file. If using local builds, make both images available to
every eligible cluster node instead.

The bundled PostgreSQL is a single instance of the official `postgres` image,
without replication or scheduled backups. To run the database elsewhere, set
`postgresql.enabled=false` and `externalDatabase.*`.

For local browser access, forward the frontend service:

```bash
kubectl port-forward service/strato-strato-control-plane-frontend 8080:3000
```

Visit `http://localhost:8080`, matching the default WebAuthn origin. Forwarding
the control-plane service exposes the API only. This browser-only setup does
not expose the agent mTLS or SPIRE endpoints; configure the external routes
below before enrolling hypervisors. Continue with
[first login](/guide/getting-started#first-login) and the
[first VM checklist](/guide/getting-started#create-your-first-vm).

Every control-plane pod applies pending database migrations before it starts
serving. PostgreSQL advisory locking serializes concurrent replicas; a migration
failure leaves the new pod unready and is reported in its logs.

Every node that can run a control-plane pod must have working NTP or equivalent
time synchronization. Strato measures replica time against PostgreSQL, warns
beyond 1 second, and refuses destructive maintenance beyond 30 seconds; alert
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

To supply your own instead, set `postgresql.auth.password` and/or
`postgresql.auth.postgresPassword` — explicit values always win and are
stored in the same secret so every consumer stays in sync.

## Production configuration

External exposure goes through the **Gateway API** (Envoy Gateway): one
LoadBalancer on `:443` carries the web UI/API, agent mTLS, and SPIRE node
attestation, routed by SNI. TLS for the web host terminates at the Gateway;
the agent and SPIRE hosts pass through untouched, because agent mTLS is
end-to-end — an edge that terminated it would strip the client certificate
(the SVID) and the control plane would reject every agent.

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

An SVID node therefore connects to `wss://agents.<host>/agent/ws` and attests
against `spire.<host>:443` — outbound-443-only, the friendliest shape for
nodes behind home networks. The chart points `EXTERNAL_HOSTNAME` at
`agents.<host>`, so the bootstrap command and telemetry-ingest origin the UI
hands you already target the passthrough listener — no manual rewrite needed.
The chart uses `TLSRoute` `gateway.networking.k8s.io/v1` when the cluster serves
it and `v1alpha2` otherwise. Tools that render without asking the cluster, such
as `helm template`, need `--api-versions gateway.networking.k8s.io/v1/TLSRoute`
to get `v1`. Deploying Envoy Gateway itself, and DNS for the three
hosts (external-dns needs `--source=gateway-httproute` and
`--source=gateway-tlsroute`), are infrastructure concerns handled outside the
chart.

WebAuthn requires the origin to exactly match the URL users visit (and HTTPS
for anything other than localhost). With `gateway.enabled` the chart derives
sensible WebAuthn defaults from the gateway web host, but setting them
explicitly is recommended.

To provision users yourself rather than letting anyone sign up, add
`strato.selfRegistrationEnabled: false`. The first account is still creatable,
so first-run setup works with it disabled — see
[Self-registration](/deployment/overview#self-registration).

### Image storage: use S3 in production

`strato.imageStorage` decides where uploaded VM image bytes (disks, kernels,
rootfs artifacts) live. The default `filesystem` backend writes into the
container's ephemeral filesystem — the chart mounts no persistent volume for
images, so uploads are lost whenever the pod restarts, and multiple replicas
each hold a different, partial set (an agent can be handed a download URL
that whichever replica answers has never heard of). The default is kept only
so a single-replica install still starts.

Production should use the `s3` backend. Any S3 API implementation works
(MinIO, Garage, Ceph RGW, R2, or AWS itself); none is bundled:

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
| `externalDatabase.*` | Use an external PostgreSQL (`postgresql.enabled: false`). `existingSecret` sources the password from a pre-provisioned Secret; `strato.database.tls` defaults to `require` for external databases. |
| `externalValkey.*` | Use an external Valkey (`valkey.enabled: false`) — Valkey is required either way. |
| `strato.secretEncryption` | Points `existingSecret` at a Secret holding the primary 32-byte key (`openssl rand -hex 32`) that encrypts recoverable stored secrets. During rotation, `previousKeysKey` names a comma-separated decrypt-only entry in the same Secret. Upgrade every replica to fallback-capable code first, without creating or rotating recoverable secrets during that compatibility rollout. Next stage the future key as previous while keeping the old primary, update the Secret, and explicitly restart and finish every replica. Only then promote the future key to primary while retaining the old key as previous and explicitly restart again. After that promotion rollout finishes, restart every replica once more with the same key configuration; this unchanged convergence rollout ensures no old-primary replica could have written after another replica's promotion audit. Remove the old key only after all four sealing summaries from the unchanged rollout report `rewrapped=0` and `unopenable=0`. External Secret changes do not change the pod template, so explicitly restart the control-plane rollout after every Secret update. |

Further hardening options (network policies, pod disruption budgets,
resource limits) are documented in the
[chart README](https://github.com/samcat116/strato/blob/main/deploy/helm/strato-control-plane/README.md).

### Separating session storage from coordination

The bundled Valkey backs two stores with opposite failure contracts.
Coordination (agent presence, sweep locks, scheduler reservations) is fail-open:
`/health/ready` reports it `degraded` and the replica keeps serving. Session
storage is not: losing it logs every signed-in user out, and readiness grades it
fatal (503). Sharing one instance therefore lets the store that is allowed to
fail take down the one that must not.

`sessionValkey` points session storage at its own endpoint. Leave `host` empty
(the default) and sessions share the coordination instance, exactly as before:

```yaml
sessionValkey:
  host: sessions-valkey-master.sessions.svc.cluster.local
  port: 6379
  password: <session-valkey-password>
  database: 0
```

The chart bundles only one Valkey — this block configures an *external* endpoint
you provide. The fields are all-or-nothing: `host` does not inherit the port or
password from `externalValkey`, so set each one the endpoint needs. Pointing
`host` at the coordination server with a different `database` is the cheap
middle ground — separate keyspaces on one instance.

### Key service

The chart runs an OpenBao server that keeps the keys behind VM and sandbox
certificates. Copy its unseal key somewhere safe after the first install:

```bash
kubectl get secret <release>-strato-control-plane-key-service \
  -o jsonpath='{.data.unseal-key}' | base64 -d
```

If you deploy with Argo CD or `helm template`, set `keyService.existingSecret`,
or every render brings a new unseal key that can't open the volume.
[Key service](/deployment/key-service) covers this, using your own OpenBao, and
backups.

### Resolving names from outside

`outsideDNS` runs a CoreDNS that answers clients on your own network for the DNS
zones a system administrator has turned on. Clients are given the VMs' private
addresses, so they also need a route to those subnets.
[Resolving names from outside](/deployment/outside-dns) covers the client side.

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

The chart always deploys a SPIRE server (StatefulSet), a spire-agent
DaemonSet, and an Envoy mTLS sidecar next to the control plane — agents
authenticate exclusively with SPIRE-issued SVIDs, so the chart refuses to
render with `spire.enabled=false`.

::: warning Envoy >= v1.39.0 required
The mTLS listener prefers `X25519MLKEM768` (hybrid post-quantum key
exchange) so recorded handshakes stay confidential against a future quantum
attacker. That group needs **Envoy v1.39.0 or newer**, which the chart pins
by default.

If you override `spire.envoy.image.tag` with something older — an
air-gapped mirror, a conservative pin — the sidecar refuses to start with
`Failed to initialize ECDH curves` and every agent loses the control
channel. Drop the group in that case:

```yaml
spire:
  envoy:
    tlsParams:
      ecdhCurves: [X25519, P-256]
```

Agents need no configuration either way: swift-nio-ssl offers the group by
default from 2.37.1, and older agents fall back to X25519 automatically, so
control plane and agents can be upgraded in either order.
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
[Docker Compose](/deployment/docker-compose#post-quantum-key-exchange-on-the-other-connections).
The Postgres advice is the same on Kubernetes.

Two pieces make the control plane a first-class member of its own trust
domain:

- A post-install/post-upgrade **entry bootstrap Job** creates the
  registration entries the chart's own pods need (via `kubectl exec` of the
  `spire-server` CLI inside the server pod, since the SPIRE images are
  distroless): a node alias covering every `k8s_psat`-attested agent, the
  control-plane container's `admin = true` entry, and the Envoy sidecar's
  server-certificate entry. Toggle with `spire.entryBootstrap.enabled`.
- The control-plane container mounts the node's **SPIFFE Workload API
  socket** (`spire.controlPlane.workloadApi`) and uses its own SVID to reach
  the SPIRE server's admin API over mTLS — that is what powers agent
  enrollment (join tokens, entry revocation) and the Workload Identity view.
  The plaintext admin socket never crosses the network.

## Upgrades

The control-plane Deployment uses Kubernetes' `Recreate` strategy. STR-275 moved
advisory locks from the legacy one-argument PostgreSQL keyspace to the disjoint
two-argument keyspace, so old and new control-plane processes do not serialize
each other. Kubernetes must terminate every old pod and close its database
sessions before it creates the replacement set. Expect a brief API and
agent-channel outage while the old pods drain and the new pods boot. PostgreSQL
keeps durable state, and agents reconnect and converge after the new pods become
ready.

For the first upgrade from a build before STR-275, make the strategy change its
own Helm revision while the old image is still pinned:

```bash
# 1. Apply the new chart without changing the running binary.
helm upgrade strato . -f my-values.yaml \
  --set-string image.tag=<current-immutable-image-tag> --wait

kubectl get deployment strato-strato-control-plane \
  -o jsonpath='{.spec.strategy.type}{"\n"}'
# Recreate

# 2. Cross the keyspace boundary only after Recreate is recorded.
helm upgrade strato . -f my-values.yaml \
  --set-string image.tag=<str-275-image-tag> --wait
```

The first step makes rollback non-overlapping too: the immediately preceding
Helm revision contains the old image and `Recreate`. If the chart was not staged
this way, do not use `--atomic` for the keyspace-changing upgrade. On failure,
stop any HPA that can rescale the Deployment, scale the control plane to zero,
wait for every new pod to terminate, and only then run `helm rollback`. Never
start an old control-plane image while a new one is still connected to the same
database.

`Recreate` covers only pods owned by this Deployment. Before crossing the
boundary, stop any blue/green Deployment, second Helm release, one-off command,
or manually launched control-plane process that shares PostgreSQL. A
PodDisruptionBudget does not turn this replacement into a rolling deployment;
the outage is intentional.

The chart still ships startup/liveness/readiness probes and a `preStop` drain
delay so old requests and agent WebSockets receive the configured shutdown
budget. See [Health checks & controlled deploys](/deployment/health-checks) for
what each probe promises and which knobs to raise for a slow database or ingress.

### Moving off the Bitnami PostgreSQL image

Charts from before December 2026 ran the bundled PostgreSQL from a Bitnami
subchart. An ordinary `helm upgrade` moves such a release to the official image
and keeps its data: the volume, PostgreSQL major version, Debian release, and
passwords stay the same. PostgreSQL restarts once, so expect a short outage.

1. Make the current revision one that you can roll back to. It names an image
   that Bitnami has removed, so point it at Bitnami's archive while you are still
   on the old chart:

   ```bash
   helm upgrade strato <old-chart-directory> -f my-values.yaml \
     --set global.security.allowInsecureImages=true \
     --set postgresql.image.repository=bitnamilegacy/postgresql --wait
   ```

2. Take a backup, as described in
   [Rolling back after migrations](#rolling-back-after-migrations).
3. Upgrade to the new chart with `-f my-values.yaml`, without the two `--set`
   options above. Do not use `--reuse-values`: it keeps the old chart's defaults,
   including its image, and the chart refuses to render with them.

Only these `postgresql` values still apply; remove any others:

- `enabled`, `image.repository`, `image.tag`, `image.pullPolicy`
- `auth.database`, `auth.username`, `auth.password`, `auth.postgresPassword`
- `primary.persistence.enabled`, `.size`, `.storageClass`
- `primary.resources`, `.nodeSelector`, `.affinity`, `.tolerations`,
  `.maxConnections`

An override that points `postgresql.image` at a Bitnami image must go too. The
chart refuses it, because that image cannot run in the new pod.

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

2. Step through the versions after the one you run, with the **new** chart. From
   1.9.6 this takes about three minutes:

   ```bash
   for version in 1.10.4 1.11.3 1.12.6 1.13.6 1.14.9 1.15.5; do
     helm upgrade strato . -f my-values.yaml \
       --set-string spire.image.tag=$version --wait || break
   done
   helm upgrade strato . -f my-values.yaml --wait
   ```

   Use the new chart for every step. SPIRE runs as UID 1000 from 1.10 on, and
   can't read the keys that 1.9.6 wrote as root until this chart's init container
   has changed their owner.

3. [Upgrade `spire-agent` on each hypervisor node](/deployment/agents#upgrading-spire-agent).

A single `helm upgrade` to the new chart jumps straight to the pinned version.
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
backup may need [new credentials](/deployment/agents#a-node-that-was-offline-too-long).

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

Before changing the workload wire version, install a paired bridge-capable
release on the control plane first, then every agent while versions still match.
Prebridge agents may receive it through ordinary matching-version updates;
otherwise install the verified bridge binary out of band. A server endpoint
cannot teach an already deployed binary a new protocol. Containerized agents
need replacement images.

While agents are online, explicitly assign the intended target artifacts using
the existing authorized update action and sandbox acknowledgement. Assignments
can start immediately: a newer bridge agent waits in authenticated update-only
mode against the older control plane. Then replace the control plane with the
target bridge-capable release using the `Recreate` procedure above. Still-old
bridge agents use their staged assignment through `GET /agent/update/v1`.
Finish within the existing assignment health budget and confirm target-version
registration before treating workloads as reconciled. Missing assignments or
verification failures require operator intervention; no incompatible workload
state is sent to bridge clients to repair skew.

For rollback, stage the previous verified bridge artifact while peers still
match, then replace the control plane with the corresponding older
bridge-capable release. Retain `<binary>.prev` for manual recovery. Nodes
without a staged assignment and rollback to prebridge binaries require an
out-of-band agent install. This procedure does not establish schema rollback
compatibility or change rollout health policy. See the full
[agent update procedure](/architecture/agent-updates#stable-bridge-exchange-str-340).

## Adding hypervisors

Agents typically run on hypervisor hardware outside the cluster. Set
`strato.externalHostname` so generated join commands point at an address
your hypervisor hosts can reach, then follow
[Deploying agents](/deployment/agents).
