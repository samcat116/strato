# Docker Compose Deployment

The supported way to run Strato on a single host without Kubernetes lives in
[`deploy/compose/`](https://github.com/samcat116/strato/tree/main/deploy/compose).
It is secure by default: `setup.sh` generates strong random secrets locally,
nothing insecure ships in the config, and authentication is always enforced.

::: tip Looking for local development?
This stack is a deployment, not a dev environment. For developing from
source, see [Local Development](/development/local-development).
:::

## Install

The host running the control-plane container must have working NTP or another
time-synchronization service. Strato measures each replica against PostgreSQL,
warns beyond 1 second, and refuses destructive maintenance beyond 30 seconds;
alert on `control_plane_clock_offset_seconds`.

Tagged releases provide a version-pinned `strato-<version>-compose.tar.gz`
archive containing this entire directory. It replaces the retired standalone
`docker-compose.release.yml` and `nginx.conf` release assets, which did not
form a complete current deployment. Download and extract the archive when
installing a release without cloning the repository; then run the same setup
commands below from the extracted directory.

```bash
git clone https://github.com/samcat116/strato.git
cd strato/deploy/compose
./setup.sh
docker compose up -d
```

Open `http://localhost` and register — the first user becomes the system
administrator.

To keep anyone else from signing themselves up afterwards, set
`SELF_REGISTRATION_ENABLED=false` in `.env` (it can be set before first run
too — the first account is always creatable). See
[Self-registration](/deployment/overview#self-registration).

### Seeding the first administrator from the command line

`bootstrap` seeds an admin user, an organization, a project, and an
admin-scoped API key on an empty deployment. Give it `--admin-email` and the
seeded account belongs to *you*: it prints a one-time claim link you open in a
browser to register your passkey.

```bash
docker compose run --rm bootstrap bootstrap \
  --admin-email you@example.com --env production
```

Use this instead of browser registration whenever you are installing from a
terminal. Bootstrapping without `--admin-email` seeds a headless account that
has no passkey and cannot sign in, *and* consumes the
first-user-becomes-admin slot — so a person registering in the browser
afterwards gets no privileges, and the deployment's admin surfaces are
reachable only through the API key.

For CI and IaC, where nobody is going to open a link, the headless shape is
still the right one:

```bash
docker compose run --rm bootstrap        # human-readable
# key only on stdout, for scripting:
docker compose run --rm -e LOG_LEVEL=warning bootstrap bootstrap --quiet --env production
```

`--quiet` prints one secret per line: the API key, then the claim URL if one
was minted.

On the `--admin-email` path the passkey is your credential, so the API key is
an extra long-lived admin secret you may not want in scrollback — add
`--no-api-key` to skip it. (It is refused without `--admin-email`, which would
leave the seeded admin with no way in at all.)

The command hard-refuses when any user already exists, and the key is printed
exactly once. The claim link is single-use and valid for seven days; its origin
comes from `WEBAUTHN_RELYING_PARTY_ORIGIN` and must match the URL you browse
to, or the passkey ceremony fails.

### Recovering a deployment with no reachable administrator

If the admin slot went to a headless account, or an administrator's claim link
expired, promote an existing account from the control-plane container:

```bash
# promote someone who can already sign in
docker compose run --rm bootstrap grant-platform-admin \
  --email you@example.com --env production

# ...or promote and mint a fresh passkey link for an account that has none
docker compose run --rm bootstrap grant-platform-admin \
  --email bootstrap@localhost.invalid --claim --env production
```

To list organizations that have no administrator binding (a failed
organization create could leave one before STR-374), run the read-only
`find-ownerless-organizations` command the same way. It grants nothing:
assign an administrator explicitly, or delete the organization.

```bash
docker compose run --rm bootstrap find-ownerless-organizations --env production
```

If `GET /api/hierarchy/validate` reports a `circular_reference`, the folders in
the loop fail authorization for everyone, including administrators, so the API
cannot move them. Name a new parent for one of them (or `--root`), then rebuild
the stored paths with `POST /api/hierarchy/repair`:

```bash
docker compose run --rm bootstrap reparent-folder \
  --folder <folder-id> --root --env production
```

The `bootstrap` service is just a one-shot control-plane container with the
same environment, so it is the right place to run any `App` subcommand. Prefer
it over `docker compose exec control-plane`, which would boot a second full
Vapor app — migrations, lifecycle handlers and all — inside the container that
is serving traffic. (If you do use `exec`, the binary is `./App`: the image's
`ENTRYPOINT` is what normally supplies it, and `exec` bypasses that.)

Either way you get a second process running the migration phase against the
same database as the running control plane. That is safe: the phase is
serialized fleet-wide by a Postgres advisory lock, so the one-shot container
waits if a migration is in flight and then finds nothing to do (STR-183).

`--claim` is refused for an account that already has a passkey — an unclaimed
invite blocks passkey enrollment, so minting one would take away the sign-in it
was meant to restore — and likewise for a disabled account or one provisioned
by OIDC/SCIM, where the link would be dead on arrival. The command runs on a
populated deployment (unlike `bootstrap`), writes an
`iam.platform_admin_granted` audit event, and its only guard is shell access to
the control plane, which is the same trust level a direct database write
already needed.

This recovery path is currently documented for Docker Compose only; on
Kubernetes, find a control-plane pod with
`kubectl get pods -l app.kubernetes.io/component=control-plane` and run the same
subcommand in it
(`kubectl exec <pod> -c strato-control-plane -- ./App grant-platform-admin …`).

### With a real hostname

```bash
./setup.sh --hostname strato.example.com
```

WebAuthn (passkey login) requires HTTPS for any hostname other than
`localhost`. Terminate TLS in front of the `proxy` service — either extend
`nginx.conf` with a TLS listener, or put Caddy/Traefik/a cloud load balancer
in front. The generated `.env` sets
`WEBAUTHN_RELYING_PARTY_ORIGIN=https://strato.example.com` accordingly.

### Options

```bash
./setup.sh --hostname localhost --port 8888   # non-standard port
```

`setup.sh` is idempotent — it never overwrites an existing `.env`. To change
non-secret settings later (hostname, version pin, log level), edit `.env`
directly and run `docker compose up -d`.

## What runs

| Service | Purpose | Notes |
|---|---|---|
| `db` | PostgreSQL 16 | Control-plane DB (durable truth, including authorization data) |
| `valkey` | Coordination + sessions | Required by the control plane (agent presence, sweep locks, scheduler reservations); password-protected. Backs both stores by default — see [Splitting session storage](#splitting-session-storage) |
| `control-plane` | API + core | Runs DB migrations automatically at startup |
| `key-service` | OpenBao | Creates and keeps the keys that sign VM and sandbox certificates. Its volume and `KEY_SERVICE_UNSEAL_KEY` [need a backup](/deployment/key-service#back-up) |
| `frontend` | Web UI | Next.js |
| `proxy` | nginx | Browser-facing entry point |
| `envoy` | Agent mTLS front | Terminates agent mTLS on `:8443`; reaches the control plane over loopback |
| `control-plane-netns` | Shared network namespace | Runs nothing but `sleep`; `control-plane`, `envoy`, `key-service` and `spire-api-bridge` live in its network namespace (see [Restarts and health](#restarts-and-health)) |
| `spire-server`, `spire-bootstrap`, `spire-agent-cp`, `spire-api-bridge`, `spire-bundle-refresher` | SPIRE stack | Issues the X.509 SVIDs agents authenticate with; `spire-bootstrap` is one-shot, `spire-agent-cp` attests again on every start, `spire-api-bridge` shares the control plane's network namespace |
| `prometheus`, `loki` | Host telemetry, control plane metrics and [alerts](/deployment/observability#alerts); VM logs | Agents reach them only through Envoy's `/ingest/*` routes; no published ports |
| `image-storage-init` | One-shot volume chown | Makes the image volume writable by the control plane's non-root user; runs on every `up` |
| `dns`, `dns-exporter`, `dns-zones-init` | DNS for outside clients | Off unless the `dns` profile is on — see [Resolving names from outside](#resolving-names-from-outside) |
| `bootstrap` | First-administrator seeding | Profile-gated; never started by `docker compose up` — see [above](#seeding-the-first-administrator-from-the-command-line) |

The one-shot services showing `Exited (0)` in `docker compose ps` is
expected.

Three host ports are published: the proxy on `${HTTP_PORT:-80}`, the Envoy
agent-mTLS listener on `${AGENT_MTLS_PORT:-8443}` (published on the
`control-plane-netns` service, whose network namespace Envoy shares), and the
SPIRE node API on `${SPIRE_NODE_PORT:-8085}`. `setup.sh` also writes the matching
`SPIRE_SERVER_PUBLIC_ADDRESS`; if you edit one later, update both. `:8443` and `:8085` must be
reachable from your hypervisor nodes, and TLS must **not** be terminated in
front of `:8443` — agent mTLS is end-to-end. Everything else stays on the
internal network.

## Secrets

`setup.sh` writes `.env` with mode 0600 containing:

- `POSTGRES_PASSWORD` — do not change after the database volume is
  initialized
- `VALKEY_PASSWORD`
- `STRATO_SECRET_ENCRYPTION_KEY` — encrypts stored secrets (OIDC client
  secrets, SSF stream auth tokens, registry pull secrets, webhook signing
  secrets) at rest in the database. Do not lose it: stored values are
  unreadable without the primary or a configured previous key.
  Deployments whose `.env` predates this key can add it at any time
  (`openssl rand -hex 32`); existing plaintext secrets are encrypted
  automatically at the next startup.
- `STRATO_SECRET_ENCRYPTION_KEYS_PREVIOUS` — comma-separated decrypt-only keys
  used temporarily while rotating the primary. It is empty normally.
- `KEY_SERVICE_UNSEAL_KEY`, `KEY_SERVICE_SECRET`,
  `KEY_SERVICE_OPERATOR_PASSWORD` — for the
  [key service](/deployment/key-service). Do not change or lose the unseal key:
  without it, every certificate authority in the key service and its backups is
  gone. On an install whose `.env` predates these, run `./setup.sh` again before
  the next `docker compose up -d`. It adds them and leaves the rest alone.
- `DNS_EXPORT_TOKEN` — lets the outside DNS exporter read the zones it serves.
  Only used with the `dns` profile.

### Rotating the stored-secret encryption key

First upgrade the control plane to a version that supports previous keys and
let that deployment finish before changing key configuration. Existing v1
ciphertext stays v1 during this compatibility rollout, so an older replica is
never handed a v2 value it cannot parse. Do not create or rotate recoverable
secrets until every replica is running the upgraded version; a newly initialized
database has no v1 rows to hold the compatibility gate closed.

Then rotate in three configuration rollouts. This staging order ensures that
every running replica can read both keys before any replica writes with the new
primary:

1. Back up `.env` and the database. Generate the future primary with
   `openssl rand -hex 32`, put that new key in
   `STRATO_SECRET_ENCRYPTION_KEYS_PREVIOUS`, and leave
   `STRATO_SECRET_ENCRYPTION_KEY` set to the old primary. Run
   `docker compose up -d` and wait for every control-plane replica to restart.
   This distributes the future key as decrypt-only before it can be used for
   writes.
2. Swap the values: set `STRATO_SECRET_ENCRYPTION_KEY` to the new key and set
   `STRATO_SECRET_ENCRYPTION_KEYS_PREVIOUS` to the old key. Run
   `docker compose up -d` again. In the control-plane logs, verify all four
   `Stored secret sealing summary` entries report `unopenable=0`. Restart once
   more with both keys present and verify every table reports both
   `rewrapped=0` and `unopenable=0`; this is the completion gate.
3. Clear `STRATO_SECRET_ENCRYPTION_KEYS_PREVIOUS`, run
   `docker compose up -d` again, and verify the same zero/zero summaries.

Never promote a new primary until every replica has first received it as a
previous key, and never replace the primary without retaining the old value as
a previous key during the promotion rollout.
If a configured keyring cannot open some rows, `/health/ready` remains HTTP 200
but reports `secrets-encryption` as degraded and
`strato_secrets_encryption_unopenable` reports per-table counts. If ciphertext
exists and no primary key is configured, startup fails and names the affected
tables instead of writing new plaintext beside it.

There is nothing to rotate before production use; the values never leave the
host.

### Other `.env` settings

`setup.sh` also writes non-secret settings derived from your hostname, and
`docker-compose.yml` honors a few more that `setup.sh` does not write —
add those to `.env` (or an override file) to change them:

| Variable | Default | Meaning |
|---|---|---|
| `SANDBOX_PREVIEW_ORIGIN` | `http://*.localhost` on localhost, else empty | Where browsers see what listens on ports inside sandboxes. See [Sandbox previews](./sandbox-previews.md). |
| `HTTP_TLS_ENABLED` | from origin scheme | Secure session cookie + HSTS. `setup.sh` sets `true` for HTTPS origins; leave `false` for plaintext `http://` or the browser drops the cookie. |
| `RATE_LIMIT_TRUSTED_PROXY_HOPS` | `1` (http) / `2` (https) | Trusted proxies in front of the control plane, for reading the real client IP — see [Rate limiting](/deployment/rate-limiting). |
| `CONTROL_PLANE_URL` | the browser origin | Published proxy origin; used as the `BASE_URL` default. |
| `BASE_URL` | `CONTROL_PLANE_URL` | Public origin for OIDC redirect URIs; OIDC login refuses to start without it in production. |
| `STRATO_GRAVATAR_ENABLED` | `true` | Frontend Gravatar profile pictures; `false` avoids third-party requests (not written by `setup.sh`). |
| `IMAGE_STORAGE_BACKEND` / `IMAGE_S3_*` | `filesystem` | Keep image bytes in an S3-compatible bucket instead of the `image_storage` volume (not written by `setup.sh`); see [Storage](/architecture/storage). |
| `DATABASE_TLS` | `disable` | Postgres TLS mode — set `require` if you point the stack at an external database (not written by `setup.sh`). |
| `DATABASE_POOL_SIZE` | `16` | Postgres connections one control-plane replica may open, from 1 through 10000. Divided across event loops (one per CPU), rounded up, with at least two per loop; replicas × this value must stay under Postgres's `max_connections`. |
| `DATABASE_LOCK_TIMEOUT_MS` | `5000` | Maximum lock wait per statement. Must be positive, at most 2147483647 ms, and shorter than `DATABASE_STATEMENT_TIMEOUT_MS`; disabled on the pinned migration session and restored afterward. |
| `DATABASE_IDLE_IN_TRANSACTION_TIMEOUT_MS` | `60000` | Terminates sessions idle inside a transaction. Positive milliseconds up to 2147483647; disabled during migrations. Connection loss is never automatically retried. |
| `DATABASE_STATEMENT_TIMEOUT_MS` | `300000` | Maximum duration of any control-plane Postgres statement, in milliseconds. Must be an integer from 1 through 2147483647; invalid values stop startup instead of leaving queries unbounded. |
| `DATABASE_MIGRATION_STATEMENT_TIMEOUT_MS` | `300000` | Timeout used only while SchemaMigrator owns its pinned connection; the serving value is restored afterward. Uses the same validation range. |
| `WEBHOOK_DELIVERY_ENABLED` | `true` | Arm user-managed webhook delivery. Disabling it leaves pending outbox rows durable until delivery is re-enabled. |
| `WEBHOOK_DELIVERY_INTERVAL_SECONDS` | `15` | Delay after no due, unleased work is claimable or a sweep error occurs. It is not a throughput limit while a healthy due backlog remains. |
| `WEBHOOK_DELIVERY_PASS_BUDGET_SECONDS` | `30` | Soft wall-clock budget for one replica's drain pass, checked between claimed batches. Must be from 1 through 3600. |
| `WEBHOOK_AUTO_DISABLE_DAYS` | `3` | Continuous delivery-failure window before a subscription is automatically disabled. |
| `OTEL_METRICS_ENABLED` | `true` | Export the control plane's own metrics, which also feed the [alerts](/deployment/observability#alerts). |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `http://proxy:4318` | Where they go. The default reaches the bundled Prometheus. For a collector of your own, use an address that the control-plane container can reach. |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `http/protobuf` | Set `grpc` if `OTEL_EXPORTER_OTLP_ENDPOINT` is a gRPC collector, usually on port 4317. |

PostgreSQL transaction recovery is opt-in on workload creation, IPAM attachment,
network mutations, and load-balancer mutations. A
confirmed `40001`, `40P01`, or `55P03` abort retries the complete transaction up
to three times with jittered backoff after rollback. Unique violations retry
only for explicitly named allocation/default-group race indexes.
Exhausted attempts and confirmed aborts on other API paths return `503` with
`Retry-After: 1`. On routes that support `Idempotency-Key`, reuse the same key
when retrying a mutation; the header does not provide replay protection on
other routes.
Cancellation, connection loss, and unknown commit outcomes are never replayed
automatically. Already-closed pinned connections fail immediately rather than
posting another statement or rollback through the legacy SQL bridge.
Audit and webhook outbox rows roll back with failed attempts;
agent dispatch and webhook delivery remain outside the retry boundary.

SCIM external-ID upsert separately retries only its own named unique INSERT
race, with at most three attempts and a reread/update of the winning row.
Lookup/update errors and unrelated INSERT errors propagate immediately;
exhaustion preserves the original PostgreSQL error. Inside an outer transaction,
the insert error propagates to that transaction's owner without local replay.

`strato_database_transaction_aborts_total` reports SQLSTATE class and retry or
exhaustion outcome. Advisory waits of at least one second also produce a
namespace-scoped warning and `strato_advisory_lock_slow_waits_total`, including
failed acquisitions. This does not define or enforce a global order for row
locks; the debug advisory-lock ledger retains its existing advisory ordering.

The webhook outbox has a fixed pending ceiling of 10,000 rows per subscription.
When enqueueing would overflow it, the same transaction moves the oldest
unclaimed overflow rows into visible `dropped` delivery history. This is a
safety invariant rather than an operator-tunable setting.

## Splitting session storage

The single `valkey` service backs two stores with opposite failure contracts:

- **Coordination** (agent presence, sweep locks, scheduler reservations,
  rate-limit counters) is *fail-open*. Losing it degrades
  convergence, never correctness — agents keep converging via their
  unconditional desired-state refetch, and `/health/ready` grades it `degraded`
  while still serving traffic.
- **Session storage** cannot fail open at all. Losing it logs every signed-in
  user out at once, and since passkeys are the only interactive authentication,
  everyone re-authenticates with a security key. `/health/ready` grades it fatal.

Sharing one instance means the store that is *allowed* to fail takes down the one
that must not. To separate them, set the `SESSION_VALKEY_*` variables on the
`control-plane` service (a commented block in `docker-compose.yml` shows both
forms). Leave them unset and sessions follow the coordination endpoint, which is
the default and needs no change on upgrade.

These variables are **all-or-nothing**: `SESSION_VALKEY_HOST` does *not* inherit
`VALKEY_PORT` or `VALKEY_PASSWORD`, so a partially-set group can never produce a
half-merged endpoint. Set every field the session endpoint needs.

| Variable | Default |
|---|---|
| `SESSION_VALKEY_HOST` | unset — sessions use the coordination endpoint |
| `SESSION_VALKEY_PORT` | `6379` |
| `SESSION_VALKEY_PASSWORD` | none |
| `SESSION_VALKEY_DATABASE` | `0` |

The cheapest useful split is one server, two keyspaces — point
`SESSION_VALKEY_HOST` at the same `valkey` service with
`SESSION_VALKEY_DATABASE=1`. A coordination `FLUSHDB` then no longer logs
everyone out, at no extra infrastructure. A second instance buys full isolation.

## Resolving names from outside

Clients on your own network can resolve the names in a Strato DNS zone, such as
`web.acme.internal`, through a CoreDNS that runs beside the control plane. They
are given the VMs' private addresses, so they also need a route to those subnets.

This is off by default. To turn it on, add these to `.env` and run
`docker compose up -d`:

```bash
COMPOSE_PROFILES=dns
# This host's own addresses to answer on, with spaces between them.
DNS_LISTEN_ADDRESSES=192.0.2.10
# The networks that may ask. Everyone else is refused.
DNS_ALLOWED_CLIENTS=192.0.2.0/24 2001:db8:14::/64
# Only if .env was written before this setting existed: openssl rand -hex 32
DNS_EXPORT_TOKEN=...
```

Then a system administrator turns on each zone that outside clients may resolve:

```bash
strato dns zone inbound enable <zone-id>
dig @192.0.2.10 web.acme.internal
```

A change to a record or a VM is answered within a few seconds. If the control
plane is down, CoreDNS keeps answering from the last zone files.

- `dns` uses the host's network, so it sees each client's own address. Nothing
  else on the host may hold port 53 on the addresses you list. Do not list
  `0.0.0.0`: on a host that is also a hypervisor, Strato's guest DNS server
  already holds port 53 on other addresses.
- Without `DNS_LISTEN_ADDRESSES` or `DNS_ALLOWED_CLIENTS`, `dns` does not start,
  and `docker compose logs dns` names the missing setting.
- To keep a copy of the zones on another DNS server, list its IP addresses in
  `DNS_TRANSFER_TO`. It may then copy whole zones and is told of changes.
- Clients normally keep their own DNS server, which forwards these zones here. See
  [Resolving names from outside](/deployment/outside-dns) for how to set that up.

## Version pinning

The compose file uses the published images
(`ghcr.io/samcat116/strato-control-plane`, `ghcr.io/samcat116/strato-frontend`).
The default tag is `main`, which is rebuilt on every main-branch merge. For a
reproducible deployment, pin an immutable per-commit build in `.env`:

```bash
STRATO_VERSION=main-abc123def456
```

Once versioned releases are published, a release tag (e.g. `v0.5.0`) works the
same way.

To build from source instead (for example before a release is published), put
the `build:` settings in an untracked `docker-compose.override.yml`. Keep the
published-image defaults in the tracked Compose file unchanged.

## Operations

```bash
docker compose ps                  # status
docker compose logs -f control-plane
./redeploy.sh                      # pull + redeploy control-plane
./redeploy.sh frontend             # just the frontend; `all` for both
./smoke-test.sh --api-key sk_...   # verify the assembled stack via the proxy
docker compose down                # stop (data persists)
docker compose down -v             # stop and WIPE all data
```

`redeploy.sh` stops the old control plane before it starts the new one. That
order is a correctness requirement when crossing STR-275. Old one-argument and current two-argument advisory locks occupy
disjoint PostgreSQL keyspaces, so never run a second blue/green Compose project
against the same database during that upgrade. `redeploy.sh` stops the old
control-plane process and closes its database sessions before starting the new
one; rollback through the helper has the same non-overlapping boundary.

`smoke-test.sh` exercises the stack *through* the proxy (health, auth
rejection, image full and ranged downloads with strict header checks, the
Envoy mTLS listener). It needs a write-scoped API key, and is worth running
after every deploy: some bugs only manifest between the control plane and a
strict proxy, invisible to unit tests and direct-to-container curl.

::: tip Envoy v1.39.0 or newer
The agent mTLS listener prefers `X25519MLKEM768`, a hybrid post-quantum key
exchange that keeps recorded handshakes confidential against a future
quantum attacker. It requires **Envoy v1.39.0 or newer**, which
`docker-compose.yml` pins — a `docker compose pull` picks it up.

If you pinned an older Envoy in a `docker-compose.override.yml`, the proxy
will fail to start with `Failed to initialize ECDH curves`. Either drop the
override or remove `X25519MLKEM768` from `ecdh_curves` in
`spiffe/envoy.yaml`. Agents need no change: swift-nio-ssl offers the group
by default from 2.37.1 and older agents fall back to X25519, so the control
plane and agents can be upgraded in either order.

[Observability](/deployment/observability#envoy-and-post-quantum-key-exchange)
shows how to see which connections use it, and
[Post-quantum key exchange on the other connections](#post-quantum-key-exchange-on-the-other-connections)
covers the parts of a deployment you run yourself.
:::

### Restarts and health

The stack recovers by itself from a crash of any one service and from a host
reboot. Docker ignores `depends_on` in both cases and starts everything at once,
so services wait for what they need. The control plane, for example, waits up to
30 seconds for Postgres (`STRATO_DATABASE_STARTUP_TIMEOUT_SECONDS`).

`docker compose ps` shows the health of each path separately:

- `control-plane` is healthy once `/health/ready` passes, which needs Postgres
  and finished migrations.
- `envoy` is healthy when an agent could connect: it holds its SPIRE certificate
  and reaches the control plane. The web UI can work while this one fails.
- `proxy` is healthy when a browser could reach the control plane.

If one is unhealthy, <code v-pre>docker inspect --format '{{json .State.Health.Log}}'</code> on
its container shows the reason.

On `down` and on `up -d` upgrades the control plane drains in-flight requests
and agent WebSockets within `stop_grace_period` (60s). See
[Health checks & controlled deploys](/deployment/health-checks).

::: warning Upgrading a stack without `control-plane-netns`
The agent port moved from `control-plane` to `control-plane-netns`. If your
`docker-compose.override.yml` sets `ports:` or `networks:` on `control-plane`,
move them to `control-plane-netns`, or Compose refuses to start. Then run
`docker compose up -d` or `./redeploy.sh`; agents reconnect on their own.

To go back to an older compose file, add `--remove-orphans` to
`docker compose up -d`. Otherwise `control-plane-netns` keeps the agent port.
:::

### Upgrading SPIRE

`docker-compose.yml` pins the SPIRE version, so pulling a newer copy of this
directory can bring a newer SPIRE. SPIRE supports upgrading its server one minor
version at a time, and the server before the agents on the nodes. Nodes stay
enrolled, and running VMs are not affected. The site stays up, except for a brief
restart if the pull also changed the control plane.

1. Back up the SPIRE server. An older SPIRE refuses a database that a newer one
   has opened, so this is the only way back. The file holds the keys that sign
   every node's certificate: keep it private, and delete it when you no longer
   need it.

   ```bash
   docker compose stop spire-server
   (umask 077; docker compose cp spire-server:/var/lib/spire/server - > spire-server-backup.tar)
   docker compose start spire-server
   ```

2. See which version runs, then step the server through the ones after it. From
   1.9.6 to 1.16.1 this takes about two minutes:

   ```bash
   docker compose exec spire-server spire-server --version

   for version in 1.10.4 1.11.3 1.12.6 1.13.6 1.14.9 1.15.5 1.16.1; do
     SPIRE_VERSION=$version docker compose up -d --wait spire-server || break
   done
   ```

3. Bring the rest of the stack to the pinned version:

   ```bash
   docker compose up -d
   ```

4. [Upgrade `spire-agent` on each node](/deployment/agents#upgrading-spire-agent).

A plain `docker compose up -d` without step 2 takes the server to the pinned
version in one jump. SPIRE does not support that, but going from 1.9.6 to 1.16.1
this way worked when we tested it, and the nodes stayed enrolled.

To go back, restore the backup and start the version it came from:

```bash
docker compose stop spire-server
docker compose run --rm --no-deps -T spire-server \
  sh -c 'rm -rf /var/lib/spire/server/* && tar -C /var/lib/spire -xf -' \
  < spire-server-backup.tar
SPIRE_VERSION=1.9.6 docker compose up -d
```

Set `SPIRE_VERSION` in `.env` to stay on that version. A node whose certificate
was renewed after the backup may be refused, because the restored server doesn't
know the new certificate. Certificates last an hour and are renewed halfway
through. [Renew that node's credentials](/deployment/agents#a-node-that-was-offline-too-long).
Nodes that already run the newer `spire-agent` keep working with the older server.

## Post-quantum key exchange on the other connections

Traffic recorded today can be decrypted later if its key exchange is classical.
Agent connections are covered by the Envoy listener above, and the SPIRE server's
port by SPIRE 1.16 or newer. Two connections
depend on software you choose:

- **Browsers and the CLI to your HTTPS proxy.** The proxy in front of nginx
  terminates TLS, so its key exchange is what counts. Caddy 2.10 and newer, and
  nginx built with OpenSSL 3.5 or newer, use `X25519MLKEM768` by default. If you
  set the groups yourself (`curves` in Caddy, `ssl_ecdh_curve` in nginx),
  include it first. On Kubernetes see
  [the Gateway section](/deployment/kubernetes#post-quantum-key-exchange-at-the-gateway).
- **The control plane to an external Postgres.** The control plane offers the
  hybrid group, but Postgres does not accept it by default. It needs
  PostgreSQL 18 or newer built with OpenSSL 3.5 or newer, and this in
  `postgresql.conf`:

  ```ini
  ssl_groups = 'X25519MLKEM768:X25519:prime256v1'
  ```

  Older versions have only `ssl_ecdh_curve`, which cannot name a hybrid group.
  The bundled Postgres uses no TLS and stays on the Compose network.

To check an HTTPS endpoint, use OpenSSL 3.5 or newer and offer only the hybrid
group. A server without it fails the handshake:

```bash
openssl s_client -connect strato.example.com:443 -servername strato.example.com \
  -groups X25519MLKEM768 </dev/null 2>&1 | grep 'Negotiated TLS1.3 group'
```

Postgres starts TLS after its own greeting, so add `-starttls postgres` and use
its port.

## Adding hypervisors

See [Deploying agents](/deployment/agents). The control plane hands agents
the URL from `EXTERNAL_HOSTNAME` in `.env`, so make sure it is reachable from
your hypervisor hosts.

### Observed inventory safety

| Variable | Default | Meaning |
| --- | --- | --- |
| `OBSERVED_INVENTORY_MINIMUM_RESOURCES` | `3` | Absolute floor for destructive absences in one established report; nonnegative. |
| `OBSERVED_INVENTORY_PERCENT_OF_PLACED` | `25` | Percentage limit (0–100); both limits must be exceeded to refuse an established report. |
| `OBSERVED_INVENTORY_ALLOW_BULK_LOSS` | `false` | Deliberate operator override after verifying loss or a bulk drain. Restore to false afterward. |

A first destructive inventory after registration is refused regardless of the
limits, unless the agent confirms each missing resource as a deletion it was asked
for, or the explicit override is enabled. An agent restarted during a delete can
therefore show a refusal until its first desired-state sync. Refused inventories appear on
the agent's workload-safety card and suppress placements. Recover the host's
inventory before overriding: an empty report is not proof that guests or their
storage are gone. See [control-plane architecture](../architecture/control-plane.md#observed-inventory-blast-radius-guard-1428).
