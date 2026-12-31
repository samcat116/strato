# Health Checks and Controlled Deploys

The control plane exposes three unauthenticated endpoints under `/health`. This
page covers what each one promises, how readiness grades each dependency, and
how to drain and replace replicas without dropping work.

## The endpoints

| Endpoint | Touches dependencies? | Use it for |
| --- | --- | --- |
| `GET /health` | No | Human/scripted "who is answering?" — returns build identity |
| `GET /health/live` | No | Liveness probes: is the process wedged? |
| `GET /health/ready` | Yes | Routing decisions: should this replica receive traffic? |

All three return the same JSON shape. `/health` and `/health/live` carry only
the application check (`{ "name": "application", "status": "up" }`);
`/health/ready` carries the dependency checks:

```json
{
  "status": "healthy",
  "timestamp": "2026-07-20T18:22:04Z",
  "checks": [
    { "name": "database",           "status": "up" },
    { "name": "migrations",         "status": "up" },
    { "name": "coordination",       "status": "up" },
    { "name": "session-store",      "status": "up" },
    { "name": "secrets-encryption", "status": "up" }
  ],
  "identity": {
    "instanceId": "6F2C…",
    "startedAt": "2026-07-20T18:19:51Z",
    "version": "v0.14.2",
    "gitSHA": "9f46417…",
    "environment": "production"
  }
}
```

A check that is not `up` also carries an `error` string. `identity.instanceId`
is regenerated on every process boot, so two replicas, or a stale duplicate
that has claimed the port, are distinguishable by it.

## Readiness semantics

`/health/ready` answers with the **HTTP status**, not just the body. Anything
routing traffic reads the code:

| Code | `status` | Meaning |
| --- | --- | --- |
| 200 | `healthy` | Every dependency reachable |
| 200 | `degraded` | A fail-open dependency is down; still serving |
| 503 | `unhealthy` | A required dependency is unreachable |
| 503 | `draining` | Shutdown requested; finishing in-flight work |

The checks are graded, because the dependencies are not equally fatal:

| Check | Grade | Why |
| --- | --- | --- |
| `database` | Fatal | Nothing works without Postgres. Probed with `SELECT 1`, so the probe stays cheap at any fleet size. Authorization evaluates in-process against the same database and needs no check of its own. |
| `migrations` | Fatal | A reachable database says nothing about whether this process finished applying schema to it. |
| `coordination` | Degraded | The coordination store is fail-open (see [multi-replica](../architecture/multi-replica.md)); agents still converge through their unconditional desired-state refetch. |
| `session-store` | Fatal with its own endpoint, degraded when shared | See below. Absent when sessions are not Valkey-backed (the test environment). |
| `secrets-encryption` | Degraded | Some stored secrets cannot be opened with the configured keys. The `error` gives the count per table. |
| `drain` | Fatal | The only check reported once shutdown has begun. |

The `session-store` grade follows whether a failure can be local to one
replica, because that is the only case where pulling the replica helps:

- **Its own endpoint** (`SESSION_VALKEY_HOST` set): it can fail while the
  replica is otherwise healthy, and a replica that cannot read sessions cannot
  authenticate a browser. 503 lets the load balancer send that traffic to a
  replica that can.
- **Shared with coordination** (the default): it fails for every replica at
  once, so 503 everywhere would shift traffic nowhere and only drop the traffic
  that sessions do not back. Agents authenticate by SPIFFE/SPIRE mTLS, API-key
  and CLI clients by key, and the reconciler needs only Postgres.

To make the fatal grade meaningful, give sessions their own endpoint; see
[Splitting session storage](./docker-compose.md#splitting-session-storage).

### Liveness never follows readiness

`/health/live` stays 200 through a dependency outage and through a drain. If
liveness probed Postgres, a database blip would restart every replica at once
and kill the in-flight work that a drain exists to protect.

Readiness pulls a replica from rotation. Liveness kills it. The two must not be
triggered by the same conditions.

## Graceful shutdown

On `SIGTERM` the control plane flips to `draining` immediately: `/health/ready`
starts returning 503 before the process stops accepting connections, so a load
balancer still polling gets a definitive answer instead of a connection reset.
It then closes the WebSockets of its agents, consoles and shells with code 1001
(going away). Agents connect again by themselves.

Waiting long polls are answered at once, and other running requests get up to 20
seconds. Background work, such as marking the replica's agents offline, then
gets up to 10 seconds, and 5 more after it is told to stop. Only after that does
the process close its database connections. A stop therefore takes at most about
35 seconds. A request that is still running then may end the process with an
error, and the log says so.

The process cannot delay its own shutdown once Vapor has begun it, so the drain
*window* is the orchestrator's job.

### Kubernetes

The Helm chart wires this up by default:

```yaml
startupProbe:
  enabled: true
  path: /health/live        # dependency-free; boot time is what it bounds
  periodSeconds: 5
  # Keep this budget above the migration lock timeout (4 minutes by default)
  # so the named timeout reaches logs before kubelet restarts the process.
  failureThreshold: 60      # allow 5 minutes for migrations on boot

terminationDrain:
  enabled: true
  seconds: 15               # preStop delay before SIGTERM

terminationGracePeriodSeconds: 60
```

The control-plane Deployment uses the `Recreate` strategy: Kubernetes drains
and terminates every old pod before it creates the new set, so two versions
never serve the same database together. The probes and drain window still
protect in-flight work, but a chart upgrade has a brief period with no serving
control-plane pod. See [Upgrades](./kubernetes.md#upgrades).

Endpoint removal and `SIGTERM` are delivered concurrently, and endpoint removal
is asynchronous: kube-proxy, the Gateway, and any external load balancer learn
about it at their own pace. The `preStop` sleep holds `SIGTERM` back until that
has happened. Without it the process can stop accepting connections while
callers are still routed to it, which shows as connection-refused errors on
every deploy.

Raise `terminationDrain.seconds` above your ingress's endpoint-refresh interval,
and keep `terminationGracePeriodSeconds` comfortably above
`terminationDrain.seconds` plus your longest in-flight request.

While a `startupProbe` is pending, Kubernetes suspends the liveness and readiness
probes, so `startupProbe.periodSeconds × failureThreshold` bounds a slow boot,
not `livenessProbe.initialDelaySeconds`.

### Docker Compose

The `control-plane` service has a `healthcheck` that polls `/health/ready`, with
a 300s `start_period` that covers migrations, and a `stop_grace_period` of 60s
in place of Docker's 10s default, so a drain is not killed halfway through.

`/health/ready` says nothing about agents, which connect through Envoy. The
`envoy` service has its own health check for that path; see
[Restarts and health](./docker-compose.md#restarts-and-health).

## Blue/green cutover

The Helm chart and `redeploy.sh` never run two versions together. A blue/green
deployment that you manage yourself can use this sequence:

1. Bring up the green replicas. They bind their port only after migrations and
   boot-time backfills finish, and report `healthy` once every required
   dependency answers.
2. Wait for `GET /health/ready` → 200 on every green replica. Confirm
   `identity.gitSHA` matches the build you intended to ship — this is the check
   that catches a cutover to a stale image.
3. Shift traffic.
4. `SIGTERM` the blue replicas. Each reports `draining`/503 at once, the load
   balancer drops it, and in-flight requests and agent WebSockets finish inside
   the grace period.

Agents reconnect on their own and converge through their periodic desired-state
sync, so an agent connection cut mid-cutover costs a reconnect, not correctness.

::: warning Only between versions that can share a database
Blue and green run against the same database. A migration that green applies at
boot is immediately visible to the blue replicas that still run, so every schema
change deployed this way has to be readable by the previous version. The two
versions must also take the same PostgreSQL advisory locks; a release that
changes them cannot overlap its predecessor. When in doubt, stop every blue
process and wait for its database sessions to close before you start green.
Moving traffic away from blue is not enough: it can still run background work
or hold an agent connection.
:::
