# Multi-Replica Control Plane

The control plane supports running multiple replicas (issue #261, phase 3 of
the reconciliation architecture — see the tracking issue #262). This document
describes how state and agent connectivity are shared across replicas, and
what happens during deploys and failures.

## State ownership

| State | Where it lives | Notes |
|---|---|---|
| Desired + observed VM state, mutation trail | PostgreSQL | The only durable truth (issues #259, #260) |
| Agent registry (resources, status, heartbeat age) | PostgreSQL (`agents` table) | Written by whichever replica hears from the agent |
| Agent liveness | Valkey `agent:{name}:presence` (TTL 60s) | Refreshed on every heartbeat |
| Desired-state doorbell | Valkey pub/sub `agent:doorbell` | A single fleet-wide broadcast, not `replica:{id}:`-scoped. Latency optimization only (STR-146) |
| Policy-set change broadcast | Valkey pub/sub `policy-set:version` | A broadcast, not `replica:{id}:`-scoped — every replica refreshes its compiled Cedar policy set; backstopped by a 30s periodic re-read |
| Placement reservations, sweep locks | Valkey (`resv:*`, `lock:sweep:*`) | Phase 0 (issue #258) |
| Minted exec sessions waiting for a client | Valkey `guest-session:{id}:pending` (TTL 60s) | Lets a client attach on another replica than the one that minted; the attach itself is decided in PostgreSQL, so one client wins (STR-316). Holds the command and its environment for that minute |

The stuck-**convergence** sweep is deliberately absent from that table
(STR-147). Marking a resource degraded past its deadline is idempotent and
convergent, so every replica runs it lock-free; the one non-idempotent effect —
the completion webhook — is claimed by a conditional `UPDATE` on the deadline
column rather than by a cluster singleton. The stuck-*operation* sweep it
replaced, and the `lock:sweep:stuck_operations` singleton it needed because its
verdict was a state transition two writers could disagree about, went with the
operations table in STR-152.
| Image download grants | Valkey `imggrant:agent:{agentId}:image:{imageId}` (TTL 30m) | Written by the replica that emits the download URLs; read by whichever replica serves the fetch (issue #562) |
| Browser sessions | Valkey `vrs-{sessionID}` (idle TTL, `SESSION_TTL_SECONDS`) | **Not** coordination state — a separate store with the opposite failure contract (below) |

Everything above the session row is coordination state, and every key in it
satisfies one invariant: flushing the store cannot make durable state or a
hypervisor's physical capacity incorrect. Presence keys are rewritten by the
next heartbeat, sweep locks gate idempotent work, and losing a placement
reservation can at worst send a create to a node that filled after selection.
That node refuses the create; its admission ledger, not Valkey, prevents host
overcommit.

Sessions satisfy nothing of the sort — losing them logs every signed-in user out
at once, and passkeys are the only interactive authentication. So the two stores
are **separately configurable** (issue #855): coordination uses `VALKEY_*`,
sessions use `SESSION_VALKEY_*` and fall back to the coordination endpoint when
unset. One instance by default; two clients whenever the endpoints differ. Until
an operator splits them, a coordination-store problem still logs everyone out —
that is the coupling the split exists to let you remove.

The cross-replica seam is `ReplicaMessageBridge` (`app.replicaBridge`): it owns
the desired-state doorbell and the subscription lifecycle — composing
`CoordinationService` (the Valkey / in-memory `CoordinationStore` adapters) and
delegating the one operation that needs local state (acting on a doorbell) back
to `AgentService` through a narrow `ReplicaBridgeDelegate`. It used to own two
more things, socket-route recording and correlated RPC forwarding, and both went
with the exchanges that read them (STR-152). `AgentService` keeps only
per-connection socket bookkeeping (the socket map and per-agent report
ordering); it holds no cross-request in-memory state. Any replica can serve any
HTTP request.

## Cluster time

PostgreSQL is also the source of truth for durable time. Each 30-second
maintenance pass reads `clock_timestamp()` once and threads that `ClusterInstant` through
heartbeat staleness, convergence, retention, finalizer, command, and rollout
decisions. Accepting transactions use the same database clock when they stamp
deadlines, sampling it after admission and row locks so lock waits do not spend
the resulting convergence budget. A replica-local `Date()` is not a valid clock
for durable state.

The maintenance read also measures PostgreSQL-minus-replica wall-clock offset.
`control_plane_clock_offset_seconds` exports the signed value per process; the
control plane warns beyond 1 second and declines sandbox expiry, snapshot
retention, and orphaned-resource reaping beyond 30 seconds. The predicates
already use database time, so the 30-second fence is a fail-closed backstop,
not the primary correctness mechanism.

Hosts and Kubernetes nodes that run control-plane replicas must therefore have
working time synchronization. Some request-path credential checks (API keys,
SCIM tokens, OAuth device codes, role bindings, and WebAuthn challenges) avoid
a database clock round trip and compare against the local clock. Keep every
replica within the 1-second warning tolerance and alert on the offset gauge.

## Desired state: pull plus a broadcast doorbell

Desired state is **fetched by the agent**, not pushed to it (ADR 0001 stage 10,
STR-146). The agent long-polls `GET /agent/desired-state` on the Envoy SVID-mTLS
listener; whichever replica the load balancer picks assembles the sync from
PostgreSQL and serves it. There is no routing directory in this path at all —
which replica an agent's socket happens to be on is simply not a question the
mutation path has to answer.

- **On mutation** the serving replica writes desired state to PostgreSQL, acts
  on it locally (waking a poll parked here), and publishes the agent's key on the one
  `agent:doorbell` channel. Every replica evaluates that broadcast against its
  own parked polls; at most one can act, and the rest no-op. The
  payload carries the publisher's replica id so a replica ignores its own echo.
- **Fleet-wide mutations** (security groups, networks, site topology, floating
  IPs) ring the wildcard key `*` rather than enumerating the fleet. Before
  STR-146 these reached only the agents socketed to the calling replica, so in
  a multi-replica deployment the rest waited out the forced periodic pass.
- **Parked polls answer `304`** when nothing changed, validated by an ETag that
  is a **SHA-256 digest of the assembled payload** — not a per-replica counter.
  A counter would either collide across replicas (a wrong `304`, stranding the
  agent) or miss on every cross-replica poll (a full payload every time, so the
  agent re-polls immediately and the fleet spins). A digest is replica-
  independent and has no missed-bump failure mode.
- **Lost doorbells are safe by design**, and so is a wrong ETag: the agent
  re-fetches **unconditionally** every `desired_state_full_refetch_seconds`
  (default 300), sending no validator at all, and the control plane must answer
  that with a full payload. Doorbells and ETags are latency and bandwidth; the
  unconditional re-fetch is the correctness invariant.

### Side effects stay on the serving replica

Sync assembly is not side-effect free: it records image-download grants
(`imggrant:*`, issue #562) and mints registry credentials. Both stay at
response-assembly time on the replica serving the poll, never cached — which is
why assembled payloads are not cached anywhere, and why a conditional poll
assembles at least once even when it ends in `304`. Recording a grant for a
payload that is then discarded is safe because a grant is purely **additive**
and scoped to the placement the assembly just read; the rejected
cache-the-payload alternative is different in kind, because it would grant
against a *stale* placement and serve stale credentials.

## No remaining imperative exchanges

**No durable-resource exchange is imperative any more.** Volume operations left
this list in STR-148 (wire v31), every snapshot artifact's capture, delete and
export in STR-150 (v33) — including `sandbox_snapshot_export`, which is a
placement fact now rather than a verb — and the last three in STR-151 (v34):
VM reboot, VM restore and sandbox restore.

Those three were the hard ones, because they genuinely are *actions*: a VM that
is `running` before and after has no state delta, and "this VM should be at
checkpoint C" cannot be re-converged on, since the guest starts writing the
moment it resumes. What converted them was not a re-description but a **count**
— `kubectl rollout restart`'s trick of making the edge a state by recording how
many times it was asked for. The agent applies a nonce once, against a record it
keeps in its own durable manifest, so the exchange needs neither a reply nor a
socket.

A datastore rewind can put desired generations and edge nonces below what the
agent has durably applied. VM and sandbox report merging rejects evidence above
the locked current desired generation, exposes a degraded diagnostic, and leaves
desired state and nonces untouched. A stale success cannot clear a current
failure; a valid current observation can. Resource conditions and historical
mutation verdicts also reject stored observations newer than the current row.
This is a detection boundary, not a restore protocol: an agent restart retains
its manifest nonces and cannot make a lower reboot/restore request execute.
Generation epochs, nonce adoption, and operator recovery remain separate work.

Live frontend byte streams — console, interactive exec and connections to
sandbox ports — do stay imperative
by design (ADR 0001: session lifetime is a browser tab, not cluster intent),
but they are **not** correlated request/response and never travelled this path:
exec sessions cross replicas through `AgentSessionRelay`
([below](#live-sessions-across-replicas)), while `ConsoleSessionManager` and
`SandboxStreamManager` still write straight to the local socket and fail if this
replica does not hold it.
Recorded VM commands are different: the browser does not own their
lifetime, PostgreSQL owns the operation, and the same agent process re-offers a
bounded authoritative result after reconnect until whichever replica holds the
socket durably commits and acknowledges it. A monotonic agent revision and a
payload compare-and-write in PostgreSQL prevent a delayed replica from
overwriting newer recorded state.

STR-152 (ADR stage 11) deleted the operation-specific request/response path,
`AgentService.sendMessageToAgentWithResponse` and its pending continuations.
Desired state must not return to it: `ReplicaMessageBridge.call` exists again,
but only for live sessions. The TTL-bound `agent:{name}:replica` directory
and `replica:{id}:rpc` channel remain for one-way delivery when the API request
lands on a replica other than the one holding the agent socket. Guest exec and
recorded VM commands use that path; desired-state changes do not.

What that buys is the point of the whole ADR. Outside live sessions, every
remaining Valkey key and channel is a latency optimization or a duplicate-work
guard. An outage ends an exec session whose client and agent are on different
replicas, and changes nothing durable. A coordination
outage costs convergence latency and may cause an individual create to be
refused when its selected node has filled since the last heartbeat; it cannot
overcommit that node because agent admission is authoritative. There is no
directory whose staleness loses in-memory request state across a process
boundary.

### Live sessions across replicas

An exec session has a client on one replica, the *edge*, and an agent socket on
another, the *holder*, unless the load balancer happens to pick the same one.
`AgentSessionRelay` joins the two (STR-316). When both are the same replica it
steps aside and messages go straight to the socket.

- **Order and backpressure.** Messages travel as acknowledged calls on the
  existing `replica:{id}:rpc` channels. Pub/sub may drop or reorder, so each
  session has at most one batch (up to 64 KiB) in flight per direction and sends
  the next after the previous one was acknowledged.
- **No gaps.** A batch without an acknowledgement ends the session: resending
  could repeat bytes, and skipping would lose them. The holder joins
  neighbouring output of one stream while it waits, and queues at most as many
  bytes as a browser socket may (`InteractiveOutputLimits`), then ends the session.
  The edge bounds input the same way (`ExecInputQueue`) and joins small frames
  that wait. After a failed delivery it drops what waits, so the guest never sees
  input with a hole in it.
- **Leases.** The edge renews its sessions every 10 seconds. A holder that hears
  nothing for 60 seconds tells the agent to stop the process. An edge that gets
  no answer for 45 seconds, or hears that the holder forgot the session, tells
  its client. A crashed replica leaves neither a hung client nor an orphan.
- **Evidence.** The holder heard the agent, so it records what the agent proves
  about the guest (sandbox activity started or ended). Losing the relay proves
  nothing about the guest process, so it releases no activity lease.
- **Trust.** Only the replica a session was opened on may answer for it, and
  only the agent it was opened against may write into it.

Replicas have no address or credentials for each other, so the relay uses the
store they already share instead of a direct connection. The relay is keyed by
session kind; another kind of session joins by registering a receiver.

## Failure and deploy behavior

- **Replica crash**: its agents' sockets drop; agents reconnect (existing
  backoff + jitter) to surviving replicas. The old socket route and presence
  entries expire within one TTL
  (60s). The registration-triggered sync converges any drift; until reconnect
  the agent is effectively offline, and in-flight mutations settle via
  reconciliation or the stuck-convergence sweep. One cosmetic edge: a socket
  close delivered after the agent has already reconnected elsewhere marks it
  `offline` in the database until the holding replica's next heartbeat, since
  the guard that used to consult the routing key is gone.
- **Deployment replacement**: the Helm chart uses `Recreate`, so every replica
  drains and stops before the replacement set starts. STR-275 requires that
  process boundary because legacy and current advisory locks occupy disjoint
  PostgreSQL keyspaces. Startup also refuses applied migration names outside
  the binary's supported history (STR-323), including when migrations are
  disabled. This prevents an older build from becoming ready against an
  unsupported newer catalog; it does not prove mixed-version serving safe.
  `Recreate` retains a replacement availability gap in exchange for stopping
  the old set first. Rollback after schema advancement requires a build that
  supports the applied history or a compatible database backup restored with
  its matching build; do not remove migration log rows to force startup.
  Agents reconnect as they do after a crash. In-flight
  mutations are not lost — desired state and its convergence deadline live in
  PostgreSQL, and they settle from observed-state reports (or are degraded by
  the sweep and surfaced to the client, never silently dropped).
- **Coordination-store outage**: coordination fails open (issue #258 policy).
  Agents keep converging on their own unconditional re-fetch (the poll
  endpoint's Valkey grant bookkeeping is bounded and fail-open). Every
  coordination command has a two-second deadline, so the fail-open path does not
  inherit the client's 30-second command timeout. Desired-state doorbells are
  unavailable until Valkey returns, so convergence falls back to the agent's own
  poll interval. Missing placement reservations can let two replicas select the
  same last-reported capacity; the node admits one and refuses the other rather
  than overcommitting, so that create becomes degraded and can be retried.
  `/health/ready` reports `coordination: degraded` and keeps serving traffic.
- **Session-store outage**: no fail-open path exists for browser auth. Every
  signed-in user is logged out and must re-authenticate with a passkey. Agents
  (SPIFFE mTLS) and API-key/CLI clients are unaffected, and the reconciler needs
  only Postgres. `/health/ready` grades this fatal (503) **only when session
  storage has its own endpoint** — that failure is replica-local, so leaving the
  rotation sends browser auth to a healthy replica. When both stores share one
  instance (the default), every replica fails together and 503 would shift
  traffic nowhere, so it is graded `degraded` instead.
- **Dropped subscription connection**: pub/sub subscriptions live on a
  dedicated connection that the client library does not restore after a drop
  (Valkey restart, failover, network blip) — and a dead subscription is
  silent. Each replica therefore publishes a self-addressed probe on the
  doorbell channel every heartbeat tick (30s) and re-arms the subscription when
  a probe fails to round-trip, bounding the silent window to
  about two ticks. Probes are matched on the publisher's replica id: the
  doorbell channel is fleet-wide, so counting a neighbor's probe would make a
  dead subscription look alive on someone else's traffic.

## Protocol requirements

The imperative VM lifecycle path was removed with phase 3. Agents must speak
wire protocol version ≥ 2 (desired-state sync, agent ≥ the phase-2 release);
older agents are rejected at registration with the terminal
`unsupported_protocol_version` code so their operators know to upgrade.

The current control plane accepts only Protobuf workload sessions whose protocol
major matches its own (see [wire protocol](./wire-protocol.md#versioning)), so every
accepted agent uses the desired-state pull transport. Within a major, additions are
gated by negotiated capabilities rather than by a version match.

## Scaling

Set `replicaCount` in the Helm chart (`deploy/helm/strato-control-plane/values.yaml`).
Valkey and PostgreSQL are required regardless of replica count. Console
sessions are pinned to the replica that accepted the frontend's WebSocket and
the agent socket; with multiple replicas, console connections work when both
sockets land on the same replica (client retry re-resolves through the
service), which is a known limitation tracked separately.

### Coordination degradation and recovery

Coordination commands and distributed rate limiting share one process-local
failure gate per endpoint. Three consecutive command failures open the gate;
commands then return their existing degraded results immediately. After a
one-second cooldown, one caller probes the store while other callers continue
to degrade. Failed recovery probes back off to at most 30 seconds. Only that
probe closes the gate; late results from pre-outage commands cannot close it.
`COORDINATION_STORE_DEADLINE_MS` bounds commands and probes (default 2000ms,
positive integer). Session storage keeps its independent fail-closed contract.

Readiness reads the observed gate state without adding store traffic.
`strato_coordination_store_unavailable` reports degradation as a gauge and
`strato_coordination_fail_open_total{operation}` counts degraded operations.
The gate logs transitions once; individual failures are debug logs.

During an outage, rate limits remain enforced by a bounded local shadow of
windows and known lockouts. Shared counts and lockout reads are mirrored while
healthy, and locally armed lockouts are written before contacting Valkey.
Shadow expiry never slides when another count is observed. Valkey returns its
precise remaining lifetime and fixed expiry so rollover starts a fresh window;
late responses from older windows cannot overwrite newer state. Counter loss
before an active window ends preserves that window's local count and deadline.
Limits become per-replica (up to N times the fleet-wide allowance); a lockout
created exclusively on another replica cannot be discovered during a partition.
Local overflow denies new keys conservatively instead of evicting active
security state. An overflow lockout retains a single conservative expiry
horizon for unknown keys, including after capacity becomes available. A restart loses the shadow, as with a Valkey-less deployment.

Desired-state assembly writes the union of VM and volume image grants in one
TTL-refreshing store script. VM placement reserves capacity before opening its
row-locked transaction, then revalidates placement requirements and storage
inputs under the lock. Changed inputs release the reservation and replan with a
bounded budget. This optimistic replan does not retry database transaction
errors; database abort retries and idle transaction timeouts are owned by #1418.

## VM guest execution admission and presence (STR-89)

PostgreSQL serializes VM exec admission with a VM row lock. Four slots per VM
are shared by pending interactive reservations, attached interactive sessions,
and pending recorded commands. The node agent independently enforces the same
four-slot bound across live and connecting guest bridges, including recorded
commands surviving a control-plane disconnect. Retained terminal result buffers
do not consume live slots. A durable command timeout does not prove the guest
has exited; the agent gate remains authoritative in that case.

Recorded command acceptance also locks a per-project rate row and retains only
the last minute's accepted timestamps (at most 60). Rejected transactions do
not consume rate budget. Normal `actions/run` and fleet confirmation use the
shared `VMController.acceptRunCommand` transaction, which calls
`VMExecSessionLimits.admitRun` before inserting the existing `VMCommandExecution`.
Capacity is checked before changing the rate window: Fluent nested transactions
do not create savepoints, and fleet confirmation catches each refused child.
Fleet confirmation locks its project budgets in UUID order before acquiring VM
locks, preventing opposite cross-project lock acquisition. Queued children reserve
VM slots until terminal. Dispatch and repeat confirmation reuse accepted records
without charging admission again. Direct HTTP refusals return 429; fleet refusals
become explicit skipped children.

Interactive presence uses PostgreSQL leases. Pending reservations expire after
60 seconds. The socket owner renews attached leases in bounded batches on an
independent 10-second monotonic timer, so slow reconciliation sweeps cannot
delay renewal; presence expires within 60 seconds after a replica crash.
Explicit agent disconnect releases both pending and attached interactive leases
by identity key, even when no agent row remains. Repeated cleanup is harmless;
recorded command deadlines remain governed by the operation service. A renewal
refusal or database failure requests guest teardown rather than resurrecting an
expired reservation. `GET /api/vms/:id/exec-sessions` requires
`vm:read` and returns attached user attribution without argv or environment.
`POST /api/vms/:id/exec-sessions/:sessionID/terminate` requires `vm:exec` on that
VM and sets an idempotent termination request; the owner handles it on its next
session-renewal tick. `vm:runCommand` alone grants neither interactive attachment
nor termination. The browser refreshes this list every five seconds; recorded
commands remain visible through operation history.

After 15 minutes without browser stdin, EOF, or resize activity, the owner
requests termination. Guest output and WebSocket keepalives do not prolong an
abandoned terminal. Operator and idle termination use the existing serial event
pump, ordered after start delivery and before disconnect cleanup, and append one
`vm.exec.ended` fact. Existing agent socket loss still closes interactive guest
channels. These defaults are shared constants rather than deployment settings;
no Valkey coordination, authentication, or guest wire protocol changes are needed.

### Administrative agent revocation

Force-offline persists `agents.administratively_offline` before disconnecting;
only `POST /api/agents/{id}/actions/resume` releases the hold. Registration,
periodic reports, HTTP mTLS authorization, and presence refresh refuse held
agents. Resume permits normal reconnect but does not assert online status.
Only releasing an active hold clears the old heartbeat; repeated resume leaves
a healthy agent's heartbeat intact.
Report saves recheck the hold under a PostgreSQL row lock so an in-flight report
cannot overwrite the operator's status transition.

Operator teardown captures the socket replica route and sends an acknowledged
revocation RPC before clearing claims. The owner detaches outbound delivery,
stops the frame processor, discards queued frames, and closes the socket on its
event loop. It waits for the active handler before clearing presence, routes,
inventory sessions, and interactive console/exec sessions. Captured command
records keep their existing terminal-event/deadline contract. Ordinary EOF still
drains accepted final frames. Identity-keyed cleanup runs even after row deletion;
an unacknowledged remote close returns 202 with `disconnectConfirmed: false`
rather than 204, because the durable change stands but the disconnect is not
proven. An unknown socket owner also returns 202 unless this replica holds and
revokes a local connection. Coordination route loss cannot prove socket absence,
even on a retry after the durable hold has already been saved. Neither is an
error: an unreachable agent is the usual reason to remove one or force it
offline, and a caller that retried a removal would get a 404. Local identity
cleanup still runs on this path.

Live sockets periodically recheck durable agent/enrollment authority; operator
teardown stops queued frame processing before acknowledging revocation. A
deregistered agent's still-valid SVID cannot recreate its workload registration: authentication
requires a surviving agent or enrollment and holds a shared row lock while
establishing the registry mapping. Forwarded leaf certificates also schedule
socket close at `notValidAfter`, allowing the agent's ordinary reconnect to
present its rotated SVID. URI-only Envoy forwarding retains its existing trust
model and revalidates durable registration and trust-domain authority every 20
seconds, including idle connections whose route was unavailable during teardown.
