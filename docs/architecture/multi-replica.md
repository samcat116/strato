# Multi-Replica Control Plane

The control plane can run as several replicas. This page describes where state
lives, how a mutation on one replica reaches an agent connected to another, and
what happens during deploys and failures.

## State ownership

| State | Where it lives | Notes |
|---|---|---|
| Desired and observed resource state, mutation trail | PostgreSQL | The only durable truth |
| Agent registry (resources, status, heartbeat age) | PostgreSQL (`agents` table) | Written by whichever replica hears from the agent |
| Agent liveness | Valkey `agent:{key}:presence` (TTL 60s) | Refreshed on every heartbeat |
| Desired-state doorbell | Valkey pub/sub `agent:doorbell` | One fleet-wide broadcast. Latency optimization only |
| Policy-set change broadcast | Valkey pub/sub `policy-set:version` | Every replica refreshes its compiled Cedar policy set; backstopped by a 30s periodic re-read |
| Placement reservations | PostgreSQL assignment charges and provisional Valkey `resv:agent:{agentId}:*` (TTL 120s) | See [scheduler](./scheduler.md) |
| Sweep locks | Valkey `lock:sweep:{name}` (TTL 25s) | Make the singleton sweeps run on one replica per tick |
| Agent socket route | Valkey `agent:{key}:replica` | Which replica holds an agent's socket; used only for one-way delivery to live sessions and recorded commands |
| Minted exec sessions waiting for a client | Valkey `guest-session:{id}:pending` (TTL 60s) | Lets a client attach on a different replica from the one that minted. The attach is decided in PostgreSQL, so one client wins. Holds the command and its environment for that minute |
| Image download grants | Valkey `imggrant:agent:{agentId}:image:{imageId}` (TTL 30m) | Written by the replica that emits the download URLs; read by whichever replica serves the fetch |
| Browser sessions | Valkey `vrs-{sessionID}` (idle TTL, `SESSION_TTL_SECONDS`) | **Not** coordination state — a separate store with the opposite failure contract |

Everything above the session row is coordination state, and every key in it
satisfies one invariant: flushing the store cannot make durable state or a
hypervisor's physical capacity incorrect. Presence keys are rewritten by the
next heartbeat, sweep locks gate idempotent work, and losing a placement
reservation can at worst send a create to a node that filled after selection.
That node refuses the create; its admission ledger, not Valkey, prevents host
overcommit.

The stuck-convergence sweep needs no lock. Marking a resource degraded past its
deadline is idempotent, so every replica runs it; the one non-idempotent
effect, the completion webhook, is claimed by a conditional `UPDATE` on the
deadline column.

Sessions are different: losing them logs every signed-in user out, and
passkeys are the only interactive authentication. The two stores are therefore
configured separately. Coordination uses `VALKEY_*`; sessions use
`SESSION_VALKEY_*` and fall back to the coordination endpoint when unset. With
one shared instance, a coordination-store problem also logs everyone out;
splitting the endpoints removes that coupling.

The cross-replica seam is `ReplicaMessageBridge` (`app.replicaBridge`). It owns
the desired-state doorbell, the subscription lifecycle, and acknowledged
one-way calls for live sessions. It composes `CoordinationService` (the Valkey
and in-memory `CoordinationStore` adapters) and delegates acting on a doorbell
back to `AgentService` through `ReplicaBridgeDelegate`. `AgentService` keeps
only per-connection bookkeeping (the socket map and per-agent report
ordering), so any replica can serve any HTTP request.

## Cluster time

PostgreSQL is also the source of truth for durable time. Each 30-second
maintenance pass reads `clock_timestamp()` once and threads that
`ClusterInstant` through convergence, retention, finalizer, command, and rollout
decisions. Heartbeats are the exception: agents write them while the pass runs,
and one that is newer than the instant would count as invalid. So the pass reads
the clock again after it has read the heartbeats, and the write that marks an
agent offline compares with the clock at that moment. Accepting transactions use
the same database clock when they stamp deadlines, sampling it after admission
and row locks so lock waits do not spend the resulting convergence budget. A
replica-local `Date()` is not a valid clock for durable state.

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

The agent fetches desired state; the control plane does not push it. The agent
long-polls `GET /agent/desired-state` on the Envoy SVID-mTLS listener, and
whichever replica the load balancer picks assembles the sync from PostgreSQL
and serves it. The mutation path never needs to know which replica holds an
agent.

- **On mutation** the serving replica writes desired state to PostgreSQL, wakes
  a poll parked locally, and publishes the agent's key on the `agent:doorbell`
  channel. Every replica checks that broadcast against its own parked polls; at
  most one acts. The payload carries the publisher's replica id so a replica
  ignores its own echo.
- **Changes to shared resources** wake only the hosts they concern, because each
  woken host has its full state built again. `DesiredStateScope` finds them with
  one query, and each gets its own message on the channel:

  | Change | Woken |
  | --- | --- |
  | Security group rules | Network controllers of the sites the project runs in |
  | Security group attachments | The same, the workload's host, and the host a VM is moving to |
  | ACLs, load balancers, floating IP attachments | Network controller of the network's site |
  | Network settings | The network controller and the hosts of the network's workloads |
  | DNS records, attachments, zone and VM names | Hosts and network controllers of every network of the zone, in all sites |
  | Subnet or external access, uplinks, floating IP pools, Ceph, S3 gateways | All hosts of the site |
  | Create, delete, attach or detach on a VM or sandbox | Its host and the site's network controller |
  | Start, stop, resize and other workload changes, volumes, snapshots | Its host |

  If that query fails, the wildcard key `*` wakes every host. A new kind of
  change needs a case in `DesiredStateScopeTests`, which compares each host's
  state before and after it.
- **Parked polls answer `304`** when nothing changed. The ETag is a SHA-256
  digest of the assembled payload, so it is the same on every replica. A poll
  parks for at most 45 seconds.
- **Lost doorbells and wrong ETags are safe.** The agent refetches
  unconditionally every `desired_state_full_refetch_seconds` (default 300),
  sending no validator, and the control plane must answer with the full
  payload. Doorbells and ETags save latency and bandwidth; the unconditional
  refetch is the correctness invariant.

### Side effects stay on the serving replica

Sync assembly has side effects: it records image-download grants
(`imggrant:*`) and mints registry credentials. Both happen at response-assembly
time on the replica serving the poll. Assembled payloads are therefore never
cached, and a conditional poll assembles at least once even when it ends in
`304`. Recording a grant for a payload that is then discarded is safe, because
a grant is additive and scoped to the placement the assembly just read.

## What still crosses replicas

No durable-resource exchange is a request/response to an agent. Volume
operations, snapshot capture, delete and export, VM reboot, and VM and sandbox
restore are all desired state. Reboot and restore are expressed as a monotonic
nonce that the agent applies once against its own durable manifest, so they
need neither a reply nor a socket.

Two things use the `agent:{key}:replica` route and the `replica:{id}:rpc`
channel for one-way delivery when an API request lands on a replica that does
not hold the agent socket:

- **Guest exec sessions**, through `AgentSessionRelay`
  ([below](#live-sessions-across-replicas)).
- **Recorded VM commands.** PostgreSQL owns the operation. The agent re-offers
  a bounded authoritative result after reconnect until the replica holding the
  socket commits and acknowledges it. A monotonic agent revision and a payload
  compare-and-write prevent a delayed replica from overwriting newer state.

Desired-state changes never use that path. `ConsoleSessionManager` and
`SandboxStreamManager` write straight to the local socket and fail if this
replica does not hold it.

Outside live sessions, every Valkey key and channel is a latency optimization
or a duplicate-work guard. A coordination outage ends an exec session whose
client and agent are on different replicas, costs convergence latency, and may
cause a create to be refused when its selected node has filled since the last
heartbeat. It changes nothing durable and cannot overcommit a node, because
agent admission is authoritative.

### Datastore rewind

A datastore restore can put desired generations and reboot or restore nonces
below what an agent has durably applied. VM and sandbox report merging rejects
evidence above the locked current desired generation, exposes a degraded
diagnostic, and leaves desired state and nonces untouched. A stale success
cannot clear a current failure; a valid current observation can.

::: warning
This detects the conflict; it does not recover from it. An agent restart keeps
its manifest nonces, so a lower reboot or restore request does not execute.
Operators must reconcile the database and agent histories before resuming
mutations.
:::

### Live sessions across replicas

An exec session has a client on one replica, the *edge*, and an agent socket on
another, the *holder*, unless the load balancer happens to pick the same one.
`AgentSessionRelay` joins the two. When both are the same replica it
steps aside and messages go straight to the socket.

- **Order and backpressure.** Messages travel as acknowledged calls on the
  `replica:{id}:rpc` channels. Pub/sub may drop or reorder, so each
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

- **Replica crash.** Its agents' sockets drop and the agents reconnect, with
  backoff and jitter, to surviving replicas. The old socket route and presence
  entries expire within one TTL (60s). The sync on registration converges any
  drift. In-flight mutations settle through reconciliation or the
  stuck-convergence sweep. A socket close delivered after the agent has already
  reconnected elsewhere marks it `offline` in the database until the holding
  replica's next heartbeat.
- **Replica without power or network.** It closes nothing, so both sides have to
  notice. Agents ping their control plane every 10 seconds and reconnect after
  an unanswered ping. PostgreSQL drops the replica's sessions after about 20
  seconds of silence (`DatabaseSessionTimeouts`), and with them the advisory
  locks they held. Until then an agent whose lock the replica held can't
  register elsewhere.
- **Deployment replacement.** The Helm chart uses the `Recreate` strategy, so
  every replica drains and stops before the replacement set starts. Two binary
  versions are not supported serving the same database together, and startup
  refuses applied migration names outside the binary's supported history (see
  [control-plane](./control-plane.md#applied-catalog-compatibility)).
  `Recreate` accepts an availability gap during replacement. Agents reconnect
  as they do after a crash. In-flight mutations are not lost: desired state and
  its convergence deadline live in PostgreSQL.
- **Coordination-store outage.** Coordination fails open. Agents keep
  converging on their unconditional refetch. Every coordination command has a
  two-second deadline. Doorbells are unavailable until Valkey returns, so
  convergence falls back to the agent's poll interval. Two replicas can select
  the same last-reported capacity. VM and sandbox assignments recheck it
  under a PostgreSQL row lock before committing. `/health/ready` reports `coordination: degraded` and keeps
  serving traffic.
- **Session-store outage.** Browser authentication has no fail-open path. Every
  signed-in user is logged out and must re-authenticate with a passkey. Agents
  (SPIFFE mTLS) and API-key and CLI clients are unaffected. `/health/ready`
  returns 503 only when session storage has its own endpoint, because that
  failure is replica-local and leaving the rotation helps. When both stores
  share one instance (the default), every replica fails together, so it is
  graded `degraded` instead.
- **Dropped subscription connection.** Pub/sub subscriptions live on a
  dedicated connection that the client library does not restore after a drop,
  and a dead subscription is silent. Each replica publishes a self-addressed
  probe on the doorbell channel every maintenance tick (30s) and re-arms the
  subscription when a probe fails to round-trip, which bounds the silent window
  to about two ticks. Probes are matched on the publisher's replica id.

## Protocol requirements

The control plane accepts only Protobuf workload sessions whose protocol major
matches its own (see [wire protocol](./wire-protocol.md#versioning)), so every
accepted agent uses the desired-state pull transport. Within a major, additions
are gated by negotiated capabilities.

## Scaling

Set `replicaCount` in the Helm chart
(`deploy/helm/strato-control-plane/values.yaml`). Valkey and PostgreSQL are
required regardless of replica count.

::: warning Console sessions are replica-local
A console connection works only when the browser's WebSocket and the agent
socket land on the same replica. A client retry re-resolves through the
service.
:::

## Coordination degradation and recovery

Coordination commands and distributed rate limiting share one process-local
failure gate per endpoint. Three consecutive command failures open the gate;
commands then return their degraded results immediately. After a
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
errors.

## VM guest execution admission and presence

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
`VMExecSessionLimits.admitRun` before inserting the `VMCommandExecution`.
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
abandoned terminal. Operator and idle termination use the serial event
pump, ordered after start delivery and before disconnect cleanup, and append one
`vm.exec.ended` fact. Agent socket loss closes interactive guest channels. These
limits are shared constants, not deployment settings.

## Administrative agent revocation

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
records keep their terminal-event/deadline contract. Ordinary EOF still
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
present its rotated SVID. URI-only Envoy forwarding revalidates durable registration and trust-domain authority every 20
seconds, including idle connections whose route was unavailable during teardown.
