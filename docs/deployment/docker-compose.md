# Docker Compose Deployment

[`deploy/compose/`](https://github.com/samcat116/strato/tree/main/deploy/compose)
is the supported way to run Strato on one host without Kubernetes. This page
covers installing it, seeding and recovering administrators, its services and
secrets, the `.env` settings, and [updates](#updating).

`setup.sh` generates strong random secrets locally, nothing insecure ships in
the configuration, and authentication is always enforced.

::: tip Looking for local development?
This stack is a deployment, not a development environment. To develop from
source, see [Local Development](../development/local-development.md).
:::

## Install

```bash
git clone https://github.com/samcat116/strato.git
cd strato/deploy/compose
./setup.sh
docker compose up -d
```

Open `http://localhost` and register. The first user becomes the system
administrator.

- **Without cloning:** each tagged release has a version-pinned
  `strato-<version>-compose.tar.gz` archive of this directory. Extract it and
  run the same commands there.
- **Time synchronization:** the host needs NTP or an equivalent. Strato
  measures each replica against PostgreSQL, warns beyond 1 second, and refuses
  destructive maintenance beyond 30 seconds. Alert on
  `control_plane_clock_offset_seconds`.
- **Closing sign-up:** set `SELF_REGISTRATION_ENABLED=false` in `.env` to keep
  others from creating accounts. The first account can always be created. See
  [Self-registration](./overview.md#self-registration).

### Seeding the first administrator from the command line

The `bootstrap` command sets up an empty deployment with you as its
administrator, an organization and a project. It prints a one-time claim link
that you open in a browser to register your passkey:

```bash
docker compose run --rm bootstrap bootstrap \
  --admin-email you@example.com --env production
```

Use this instead of browser registration whenever you install from a terminal.
Then sign the CLI in, which also goes through your browser:

```bash
strato login --server https://strato.example.com
strato api /api/projects
```

Scripts can use that login with [`strato api`](../guide/cli.md#call-any-api-path).
`bootstrap` creates no API key.

The command refuses when any user already exists. The claim link is single-use
and valid for seven days. Its origin comes from `WEBAUTHN_RELYING_PARTY_ORIGIN`
and must match the URL you browse to, or the passkey ceremony fails. With
`--quiet`, the command prints only the link.

### Recovering a deployment with no reachable administrator

If the administrator's claim link expired, or nobody can sign in as one, promote an existing account from the control-plane container:

```bash
# promote someone who can already sign in
docker compose run --rm bootstrap grant-platform-admin \
  --email you@example.com --env production

# ...or promote and mint a fresh passkey link for an account that has none
docker compose run --rm bootstrap grant-platform-admin \
  --email you@example.com --claim --env production
```

`--claim` is refused for an account that already has a passkey, a disabled
account, and one provisioned by OIDC or SCIM. The command works on a populated
deployment, writes an `iam.platform_admin_granted` audit event, and is guarded
only by shell access to the control plane. If nobody can sign in as system admin,
it is the way back in. Otherwise, add system admins on the
[Users page](./iam.md#system-admins).

To list organizations that have no administrator binding, run the read-only
`find-ownerless-organizations` command the same way. It grants nothing: assign
an administrator explicitly, or delete the organization.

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

The `bootstrap` service is a one-shot control-plane container with the same
environment, so it is the place to run any `App` subcommand. It runs the
migration phase against the same database as the running control plane, which
is safe: a Postgres advisory lock serializes that phase, so the one-shot
container waits for a migration in flight and then finds nothing to do.

Prefer it over `docker compose exec control-plane`, which boots a second full
app inside the container that is serving traffic. If you do use `exec`, the
binary is `./App`.

On Kubernetes, run the same subcommands in a control-plane pod:

```bash
kubectl get pods -l app.kubernetes.io/component=control-plane
kubectl exec <pod> -c strato-control-plane -- ./App grant-platform-admin …
```

### With a real hostname

```bash
./setup.sh --hostname strato.example.com
```

WebAuthn (passkey sign-in) requires HTTPS for any hostname other than
`localhost`. Terminate TLS in front of the `proxy` service: extend `nginx.conf`
with a TLS listener, or put Caddy, Traefik, or a cloud load balancer in front.
The generated `.env` sets
`WEBAUTHN_RELYING_PARTY_ORIGIN=https://strato.example.com` to match. See
[WebAuthn hostname requirements](./overview.md#webauthn-hostname-requirements).

### Options

```bash
./setup.sh --hostname localhost --port 8888   # non-standard port
```

`setup.sh` never overwrites an existing `.env`; it only appends secrets that a
newer version needs. To change other settings later (hostname, version pin, log
level), edit `.env` and run `docker compose up -d`.

## What runs

| Service | Purpose | Notes |
|---|---|---|
| `db` | PostgreSQL 16 | The control plane's database: all durable state, including authorization data |
| `valkey` | Coordination + sessions | Required by the control plane (agent presence, sweep locks, scheduler reservations); password-protected. Backs both stores by default — see [Splitting session storage](#splitting-session-storage) |
| `control-plane` | API + core | Runs DB migrations automatically at startup |
| `key-service` | OpenBao | Creates and keeps the keys that sign VM and sandbox certificates. Its volume and `KEY_SERVICE_UNSEAL_KEY` [need a backup](./key-service.md#back-up) |
| `frontend` | Web UI | Next.js |
| `proxy` | nginx | Browser-facing entry point |
| `envoy` | Agent mTLS front | Terminates agent mTLS on `:8443`; reaches the control plane over loopback |
| `control-plane-netns` | Shared network namespace | Runs nothing but `sleep`; `control-plane`, `envoy`, `key-service` and `spire-api-bridge` live in its network namespace (see [Restarts and health](#restarts-and-health)) |
| `spire-server`, `spire-bootstrap`, `spire-agent-cp`, `spire-api-bridge`, `spire-bundle-refresher` | SPIRE stack | Issues the X.509 SVIDs agents authenticate with; `spire-bootstrap` is one-shot, `spire-agent-cp` attests again on every start, `spire-api-bridge` shares the control plane's network namespace |
| `prometheus`, `loki` | Host telemetry, control plane metrics and [alerts](./observability.md#alerts); VM logs | Agents reach them only through Envoy's `/ingest/*` routes; no published ports |
| `image-storage-init` | One-shot volume chown | Makes the image volume writable by the control plane's non-root user; runs on every `up` |
| `dns`, `dns-exporter`, `dns-zones-init` | DNS for outside clients | Off unless the `dns` profile is on — see [Resolving names from outside](#resolving-names-from-outside) |
| `bootstrap` | First-administrator seeding | Profile-gated; never started by `docker compose up` — see [above](#seeding-the-first-administrator-from-the-command-line) |

One-shot services show `Exited (0)` in `docker compose ps`; that is expected.

Three host ports are published. Everything else stays on the internal network.

| Port | Variable | Service | Reachable from |
|---|---|---|---|
| `80` | `HTTP_PORT` | `proxy` (web UI and API) | Browsers, the CLI |
| `8443` | `AGENT_MTLS_PORT` | Envoy agent mTLS, published on `control-plane-netns` | Hypervisor nodes |
| `8085` | `SPIRE_NODE_PORT` | SPIRE node API | Hypervisor nodes |

Do **not** terminate TLS in front of `:8443`: agent mTLS is end-to-end.
`setup.sh` writes `SPIRE_SERVER_PUBLIC_ADDRESS` to match `SPIRE_NODE_PORT`; if
you edit one, update both.

## Agent connection budgets

Set positive integers in `.env` and recreate Envoy to change these per-process
limits. Compose passes them as Envoy runtime overrides. The mounted config
also works alone with the same defaults.

| Pool | Connections | Active requests | Pending requests |
| --- | --- | --- | --- |
| WebSockets and desired-state polls | `ENVOY_PERSISTENT_MAX_CONNECTIONS=2048` | `ENVOY_PERSISTENT_MAX_REQUESTS=2048` | `ENVOY_PERSISTENT_MAX_PENDING_REQUESTS=512` |
| Other control-plane traffic | `ENVOY_GENERAL_MAX_CONNECTIONS=1024` | `ENVOY_GENERAL_MAX_REQUESTS=1024` | `ENVOY_GENERAL_MAX_PENDING_REQUESTS=256` |

Allow two active streams per agent plus reconnect overlap. Recreating the
single proxy disconnects every agent. Check the [descriptor, memory and
database budgets](./kubernetes.md#agent-connection-budgets) before raising limits.

## Secrets

`setup.sh` writes `.env` with mode 0600 containing:

- `POSTGRES_PASSWORD` — do not change after the database volume is
  initialized
- `VALKEY_PASSWORD`
- `STRATO_SECRET_ENCRYPTION_KEY` — encrypts stored secrets (OIDC client
  secrets, SSF stream auth tokens, registry pull secrets, webhook signing
  secrets) at rest in the database. Do not lose it: stored values are
  unreadable without the primary or a configured previous key. If `.env` has
  none, add one (`openssl rand -hex 32`); plaintext secrets are encrypted at
  the next startup.
- `STRATO_SECRET_ENCRYPTION_KEYS_PREVIOUS` — comma-separated decrypt-only keys,
  used only while rotating the primary. Normally empty.
- `KEY_SERVICE_UNSEAL_KEY`, `KEY_SERVICE_SECRET`,
  `KEY_SERVICE_OPERATOR_PASSWORD` — for the
  [key service](./key-service.md). Do not change or lose the unseal key:
  without it, every certificate authority in the key service and its backups is
  gone. If `.env` lacks these, run `./setup.sh` again; it adds them and leaves
  the rest alone.
- `DNS_EXPORT_TOKEN` — lets the outside DNS exporter read the zones it serves.
  Only used with the `dns` profile.

The values never leave the host, so there is nothing to rotate before
production use.

### Rotating the stored-secret encryption key

Rotate in three configuration rollouts, so that every running replica can read
both keys before any replica writes with the new one. Do not create or rotate
stored secrets while replicas of different versions are running.

1. Back up `.env` and the database. Generate the future primary with
   `openssl rand -hex 32` and put it in
   `STRATO_SECRET_ENCRYPTION_KEYS_PREVIOUS`. Leave
   `STRATO_SECRET_ENCRYPTION_KEY` set to the old primary. Run
   `docker compose up -d` and wait for every control-plane replica to restart.
2. Swap the values: set `STRATO_SECRET_ENCRYPTION_KEY` to the new key and
   `STRATO_SECRET_ENCRYPTION_KEYS_PREVIOUS` to the old key. Run
   `docker compose up -d` again. In the control-plane logs, verify that all four
   `Stored secret sealing summary` entries report `unopenable=0`. Restart once
   more with both keys present and verify that every table reports both
   `rewrapped=0` and `unopenable=0`. This is the completion gate.
3. Clear `STRATO_SECRET_ENCRYPTION_KEYS_PREVIOUS`, run `docker compose up -d`
   again, and verify the same zero/zero summaries.

Never promote a new primary until every replica has received it as a previous
key, and never replace the primary without keeping the old value as a previous
key during the promotion rollout.

If the configured keys cannot open some rows, `/health/ready` stays HTTP 200
but reports `secrets-encryption` as degraded, and
`strato_secrets_encryption_unopenable` reports the count per table. If
ciphertext exists and no primary key is configured, startup fails and names the
affected tables.

### Other `.env` settings

`setup.sh` also writes non-secret settings derived from your hostname.
`docker-compose.yml` reads more that `setup.sh` does not write; add those to
`.env` to change them.

| Variable | Default | Meaning |
|---|---|---|
| `SANDBOX_PREVIEW_ORIGIN` | `http://*.localhost` on localhost, else empty | Where browsers see what listens on ports inside sandboxes. See [Sandbox previews](./sandbox-previews.md). |
| `HTTP_TLS_ENABLED` | from origin scheme | Secure session cookie + HSTS. `setup.sh` sets `true` for HTTPS origins; leave `false` for plaintext `http://` or the browser drops the cookie. |
| `RATE_LIMIT_TRUSTED_PROXY_HOPS` | `1` (http) / `2` (https) | Trusted proxies in front of the control plane, for reading the real client IP — see [Rate limiting](./rate-limiting.md). |
| `CONTROL_PLANE_URL` | the browser origin | Published proxy origin; used as the `BASE_URL` default. |
| `BASE_URL` | `CONTROL_PLANE_URL` | Public origin for OIDC redirect URIs; OIDC login refuses to start without it in production. |
| `SELF_REGISTRATION_ENABLED` | `true` | Whether anyone can create an account from the sign-in screen. See [Self-registration](./overview.md#self-registration). |
| `DEFAULT_ORGANIZATION_ID` | unset | UUID of the organization to join on first self-enrollment. Omit the setting to disable automatic membership. See [Self-registration](./iam.md#self-registration). |
| `STRATO_VERSION` | `main` | Image tag of the control plane and frontend. See [Version pinning](#version-pinning). |
| `LOG_LEVEL` | `info` | Control-plane log level. |
| `DEFAULT_VM_CPU_TYPE` | `x86-64-v3` | [CPU type](../guide/cpu-types.md) of new x86 VMs that name none: `x86-64-v2`, `x86-64-v3`, `x86-64-v4` or `host`. |
| `RELEASE_CHECK_ENABLED` | `true` | Look for [new releases](./overview.md#new-releases) on GitHub; `false` avoids these requests. |
| `AGENT_UPDATE_HOSTS_AT_ONCE` | `1` | Hosts that automatic agent updates may restart at once, 1 to 100. See [Several hosts at once](../architecture/agent-updates.md#several-hosts-at-once). |
| `AGENT_UPDATE_SITE_PERCENT` | `10` | Most hosts of one site that they may restart at once, in percent. One is always allowed. |
| `STRATO_GRAVATAR_ENABLED` | `true` | Gravatar profile pictures in the web UI; `false` avoids third-party requests. |
| `IMAGE_STORAGE_BACKEND` / `IMAGE_S3_*` | `filesystem` | Keep image bytes in an S3-compatible bucket instead of the `image_storage` volume; see [Storage](../architecture/storage.md). |
| `DATABASE_TLS` | `disable` | Postgres TLS mode. Set `require` if you point the stack at an external database. |
| `DATABASE_POOL_SIZE` | `16` | Postgres connections one control-plane replica may open, from 1 through 10000. Divided across event loops (one per CPU), rounded up, with at least two per loop; replicas × this value must stay under Postgres's `max_connections`. |
| `DATABASE_LOCK_TIMEOUT_MS` | `5000` | Maximum lock wait per statement. Must be positive, at most 2147483647 ms, and shorter than `DATABASE_STATEMENT_TIMEOUT_MS`; disabled on the pinned migration session and restored afterward. |
| `DATABASE_IDLE_IN_TRANSACTION_TIMEOUT_MS` | `60000` | Terminates sessions idle inside a transaction. Positive milliseconds up to 2147483647; disabled during migrations. Connection loss is never automatically retried. |
| `DATABASE_STATEMENT_TIMEOUT_MS` | `300000` | Maximum duration of any control-plane Postgres statement, in milliseconds. Must be an integer from 1 through 2147483647; invalid values stop startup instead of leaving queries unbounded. |
| `DATABASE_MIGRATION_STATEMENT_TIMEOUT_MS` | `300000` | Timeout used only while SchemaMigrator owns its pinned connection; the serving value is restored afterward. Uses the same validation range. |
| `COORDINATION_STORE_DEADLINE_MS` | `2000` | Deadline for one call to the coordination store, in milliseconds, after which the caller fails open. |
| `WEBHOOK_DELIVERY_ENABLED` | `true` | Arm user-managed webhook delivery. Disabling it leaves pending outbox rows durable until delivery is re-enabled. |
| `WEBHOOK_DELIVERY_INTERVAL_SECONDS` | `15` | Delay after no due, unleased work is claimable or a sweep error occurs. It is not a throughput limit while a healthy due backlog remains. |
| `WEBHOOK_DELIVERY_PASS_BUDGET_SECONDS` | `30` | Soft wall-clock budget for one replica's drain pass, checked between claimed batches. Must be from 1 through 3600. |
| `WEBHOOK_AUTO_DISABLE_DAYS` | `3` | Continuous delivery-failure window before a subscription is automatically disabled. |
| `OTEL_METRICS_ENABLED` | `true` | Export the control plane's own metrics, which also feed the [alerts](./observability.md#alerts). |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `http://proxy:4318` | Where they go. The default reaches the bundled Prometheus. For a collector of your own, use an address that the control-plane container can reach. |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `http/protobuf` | Set `grpc` if `OTEL_EXPORTER_OTLP_ENDPOINT` is a gRPC collector, usually on port 4317. |

### Transaction retries

Workload creation, IPAM attachment, network mutations, and load-balancer
mutations retry a PostgreSQL transaction that was aborted with `40001`,
`40P01`, or `55P03`: the whole transaction, up to three times, with jittered
backoff after rollback.

- Unique violations retry only for the allocation and default-group indexes
  that are known to race.
- When attempts are exhausted, and for such aborts on other API paths, the
  response is `503` with `Retry-After: 1`. On routes that support
  `Idempotency-Key`, reuse the same key when you retry a mutation; other routes
  have no replay protection.
- Cancellation, connection loss, and unknown commit outcomes are never replayed.
- Audit and webhook outbox rows roll back with a failed attempt. Agent dispatch
  and webhook delivery are outside the retry boundary.
- SCIM external-ID upsert retries only its own unique-insert race, at most
  three times, then updates the winning row. Other errors propagate
  immediately.

`strato_database_transaction_aborts_total` reports the SQLSTATE class and
whether the transaction was retried or exhausted. An advisory-lock wait of one
second or more logs a warning and counts in
`strato_advisory_lock_slow_waits_total`.

### Webhook outbox ceiling

Each subscription may have at most 10,000 pending deliveries. An enqueue that
would exceed that moves the oldest unclaimed rows into `dropped` delivery
history in the same transaction. The ceiling is fixed.

## Splitting session storage

The single `valkey` service backs two stores with opposite failure contracts:

- **Coordination** (agent presence, sweep locks, scheduler reservations,
  rate-limit counters) is *fail-open*. Losing it slows convergence but never
  breaks correctness, and `/health/ready` reports `degraded` while still
  serving.
- **Session storage** cannot fail open. Losing it signs every user out at once,
  and everyone signs in again with a passkey.

On a shared instance, the store that is allowed to fail takes down the one that
must not. To separate them, set the `SESSION_VALKEY_*` variables on the
`control-plane` service; a commented block in `docker-compose.yml` shows both
forms. With its own endpoint, `/health/ready` grades session storage fatal (see
[Readiness semantics](./health-checks.md#readiness-semantics)).

The variables are **all-or-nothing**: `SESSION_VALKEY_HOST` does not inherit
`VALKEY_PORT` or `VALKEY_PASSWORD`. Set every field the session endpoint needs.

| Variable | Default |
|---|---|
| `SESSION_VALKEY_HOST` | unset — sessions use the coordination endpoint |
| `SESSION_VALKEY_PORT` | `6379` |
| `SESSION_VALKEY_PASSWORD` | none |
| `SESSION_VALKEY_DATABASE` | `0` |

The cheapest useful split is one server with two keyspaces: point
`SESSION_VALKEY_HOST` at the same `valkey` service with
`SESSION_VALKEY_DATABASE=1`. A coordination `FLUSHDB` then no longer signs
everyone out. A second instance gives full isolation.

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
# Only if .env has none: openssl rand -hex 32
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
  [Resolving names from outside](./outside-dns.md) for how to set that up.

## Version pinning

The Compose file uses the published images
(`ghcr.io/samcat116/strato-control-plane`, `ghcr.io/samcat116/strato-frontend`).
The default tag is `main`, which is rebuilt on every merge to the main branch.
For a reproducible deployment, pin a release tag or an immutable per-commit
build in `.env`:

```bash
STRATO_VERSION=v0.1.5              # a tagged release
STRATO_VERSION=main-abc123def456   # one main-branch build
```

[`./update.sh`](#updating) writes the version it installs here.

To build from source instead, put the `build:` settings in an untracked
`docker-compose.override.yml`. Do not edit the tracked Compose file.

## Updating

One command takes this deployment to a newer version, with its data:

```bash
./update.sh            # the newest release
./update.sh v0.1.7     # this release
./update.sh main       # the newest build of the main branch
./update.sh --check    # only look whether an update would work
```

Without a version, a deployment that runs a build of `main` gets the newest
build of `main`. Versions up to v0.1.6 came without this command. In the
directory with their `docker-compose.yml` and `.env`, start it like this:

```bash
curl -fsSL https://github.com/samcat116/strato/releases/latest/download/update.sh | bash
```

The command does these things in order:

1. It gets the new files and images, and asks the new version whether every
   enrolled agent can work with it. If one would be left behind, it names it and
   stops. Update that agent first, or remove it if its host is gone. See
   [Upgrade order](../architecture/agent-updates.md#upgrade-order).
2. It stops the control plane and backs up the database, SPIRE and the key
   service.
3. It takes SPIRE through the versions in between, installs the new files, adds
   new secrets to `.env`, and starts the new version.
4. It waits until every service is healthy.

Nothing is changed before step 2. The site is then away for about half a minute,
or a little over a minute if SPIRE is updated too. A large database takes longer.
VMs and sandboxes keep running.

Afterwards, [update the agents](./agents.md#updating-agents), and
[`spire-agent` on each node](./agents.md#upgrading-spire-agent) if SPIRE was
updated.

### Files that you changed

Your `docker-compose.override.yml` and your settings in `.env` stay as they are.
So does a file such as `nginx.conf` that you changed, if the new version has no
changes in it. If both have, the command names the file, changes nothing, and
says how to bring the two together.

In a git checkout, the command moves the checked-out branch forward to the new
version. It doesn't touch a checkout with commits of your own: merge the new
version yourself, then run it again. A deployment that builds from source is
updated with `./redeploy.sh --build all`.

### Going back

Each update keeps its backup in `backups/`, named after its time and the version
that ran before. If an update fails, the command prints how to look into it and
the command that goes back, which you can also run later:

```bash
bash backups/<backup>/update.sh --go-back backups/<backup>
```

This restores the old version, its files, and the data from before the update.
What was changed in Strato since then is lost, and Strato no longer knows VMs that
were created since then. The data it replaces is saved in the backup as
`database-replaced.dump`. If agents were updated to a new protocol version,
[they have to go back too](../architecture/agent-updates.md#rollback-order). For
a node that SPIRE refuses after going back, see
[Upgrading SPIRE](#upgrading-spire).

::: warning A backup holds every secret of the deployment
It contains `.env` with the unseal key, and the data of the key service and SPIRE.
Only your user can read it. Move it to a safe place, or delete it when you no
longer need it. The command never deletes a backup.
:::

VM images and disks aren't in the backup, because an update doesn't change them.

### With an external database

The command can't back up or restore a database outside this deployment. Stop the
control plane and make your own backup, then run
`./update.sh --database-is-backed-up`. To go back, stop the control plane, restore
that backup, and add `--database-is-restored`.

## Operations

```bash
docker compose ps                  # status
docker compose logs -f control-plane
./update.sh                        # update to the newest version, see above
./redeploy.sh                      # pull + redeploy control-plane, no backup
./redeploy.sh frontend             # just the frontend; `all` for both
./smoke-test.sh                    # verify the assembled stack via the proxy
docker compose down                # stop (data persists)
docker compose down -v             # stop and WIPE all data
```

`redeploy.sh` stops the old control plane, and so closes its database sessions,
before it starts the new one. Two control-plane versions must never serve the
same database together, so do not run a second Compose project against it
either. `--build` builds from source (with the override above) and `--no-pull`
redeploys the image that is already present.

`smoke-test.sh` exercises the stack *through* the proxy: health, auth rejection,
full and ranged image downloads with strict header checks, and the Envoy mTLS
listener. It uses the login of your current `strato` context (or `--context`), so
run `strato login` first. Run it after every deploy; some
faults appear only between the control plane and a strict proxy.

::: tip Envoy v1.39.0 or newer
The agent mTLS listener prefers `X25519MLKEM768`, a hybrid post-quantum key
exchange that keeps recorded handshakes confidential against a future quantum
attacker. It requires **Envoy v1.39.0 or newer**, which `docker-compose.yml`
pins.

With an older Envoy pinned in a `docker-compose.override.yml`, the proxy fails
to start with `Failed to initialize ECDH curves`. Drop the override, or remove
`X25519MLKEM768` from `ecdh_curves` in `spiffe/envoy.yaml`. Agents need no
change: they offer the group and fall back to X25519 when the listener lacks
it.

[Observability](./observability.md#envoy-and-post-quantum-key-exchange)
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
[Health checks & controlled deploys](./health-checks.md).

::: warning Overrides belong on `control-plane-netns`
The agent port is published on `control-plane-netns`. A
`docker-compose.override.yml` that sets `ports:` or `networks:` on
`control-plane` makes Compose refuse to start; set them on
`control-plane-netns` instead.
:::

### Upgrading SPIRE

[`./update.sh`](#updating) does steps 1 to 3 of this section. Follow them only if
you update without it.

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

4. [Upgrade `spire-agent` on each node](./agents.md#upgrading-spire-agent).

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
through. [Renew that node's credentials](./agents.md#a-node-that-was-offline-too-long).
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
  [the Gateway section](./kubernetes.md#post-quantum-key-exchange-at-the-gateway).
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

See [Deploying agents](./agents.md). The control plane hands agents the address
in `EXTERNAL_HOSTNAME` from `.env`, so it must be reachable from your
hypervisor hosts.

### Observed inventory safety

The control plane refuses an agent's inventory report that would mark too many
placed resources as gone at once. These `.env` settings tune that guard:

| Variable | Default | Meaning |
| --- | --- | --- |
| `OBSERVED_INVENTORY_MINIMUM_RESOURCES` | `3` | Absolute floor for destructive absences in one established report; nonnegative. |
| `OBSERVED_INVENTORY_PERCENT_OF_PLACED` | `25` | Percentage limit (0–100); both limits must be exceeded to refuse an established report. |
| `OBSERVED_INVENTORY_ALLOW_BULK_LOSS` | `false` | Deliberate operator override after verifying loss or a bulk drain. Restore to false afterward. |

The first destructive report after an agent registers is refused regardless of
the limits, unless the agent confirms each missing resource as a deletion it
was asked for, or the override is on. An agent restarted during a delete can
therefore show a refusal until its first desired-state sync. A refused report
appears on the agent's workload-safety card and suppresses placements on it.
Recover the host's inventory before you override: an empty report is not proof
that guests or their storage are gone. See
[control-plane architecture](../architecture/control-plane.md#observed-inventory-blast-radius-guard).
