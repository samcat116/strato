# Control Plane Code Architecture

The control plane is a Swift 6 / Vapor 4 application under `control-plane/`
(SwiftPM package `strato`). It owns the API, the database (the only durable
truth), the scheduler, authorization, and the agent WebSocket. This page maps
the code for contributors; the system-level design lives in
[overview](./overview.md), [multi-replica](./multi-replica.md),
[scheduler](./scheduler.md), and [wire-protocol](./wire-protocol.md).

## Targets and layout

Targets under `control-plane/Sources/`:

- **`App`** — the control plane, as a library. Boot files at the top level
  (`ControlPlaneMain.swift`, `configure.swift`, `routes.swift`), then:

  | Directory | Contents |
  |---|---|
  | `Controllers/` | ~43 `RouteCollection` structs, one per resource area (`VMController`, `SandboxController`, ...); WebSocket endpoints suffixed `WebSocketController` |
  | `Models/` | ~65 Fluent models plus `…DTOs.swift` bundles |
  | `Migrations/` | ~154 `AsyncMigration`s, verb-named (`Create…`, `Add…To…`, `Backfill…`, `Drop…`) |
  | `Services/` | ~69 service files (actors/structs), plus `SCIM/` and `SPIFFE/` subdirectories |
  | `IAM/` | The authorization engine: `IAMAuthorizer`, the Cedar encoding (`Cedar/`), `RoleRegistry`/`RoleBindingService`, the guardrail store, `WhoCanService`, decision recording — see [iam](./iam.md) |
  | `Middleware/` | The request pipeline: auth, rate limiting, audit, authorization |
  | `OpenAPI/` | The OpenAPI-generated handler surface (issue #583): `ProjectsAPIService.swift` implements the project routes generated from `Sources/App/openapi.yaml` (scoped by the generator config's `filter`) |
  | `Extensions/` | `Request+…` per-object authz helpers, `Application+LazyService.swift` |
  | `Telemetry/` | Static metrics facade (`Telemetry.…`) |

- **`Run`** — the executable: only `@main`, which calls
  `ControlPlaneMain.run()`. Its product is still named `App`, so the binary is
  `./App`. `App` is a library because `AppTestSupport` (a regular target)
  imports it, and SwiftPM's default build system from 6.4 on will not expose
  an executable target's module to a non-test target.

- **`SPIREServerAPI`** — a small library holding the hand-written SPIRE
  gRPC client and its generated protobuf, kept separate so generated code
  stays out of `App`. It reaches the SPIRE server either in plaintext (the
  local admin socket, or a loopback TCP bridge in front of it — the compose
  topology) or over mTLS to the server's network TCP endpoint, presenting
  the control plane's own SVID fetched from the SPIFFE Workload API
  (`SPIFFE_ENDPOINT_SOCKET`; the Kubernetes topology, where the entry must
  carry `admin = true`).

Tests are swift-testing, split across four targets by domain —
`AppIdentityTests`, `AppIAMTests`, `AppResourceTests`, `AppPlatformTests` —
over a shared `AppTestSupport` fixture library. The split is a build-time
one: a module's `-emit-module` job is single-threaded and re-runs whenever any
file in it changes, so one 59k-line target cost ~9.8s on every test edit
against ~2.4s for the four targets in parallel. Keep them roughly balanced.

## Boot sequence

`configure.swift` is the single boot function; its ordering is load-bearing:

1. Instance identity (per-process `replicaID`) and the **background task
   registry** — registered first so nothing can spawn untracked work.
2. **Middleware chain** (outermost→innermost): request logging,
   `TracingMiddleware` (one server span per request) and `MetricsMiddleware`
   (RED metrics per route), security headers, sessions
   (+ `User.sessionAuthenticator()`), bearer API-key authenticator,
   `ServiceContextRestoringMiddleware` (re-binds the trace context the
   future-based session middleware severs, so downstream spans nest under
   the request span), rate limiting, audit, API-key scoping, user-security
   (SSF revocation enforcement), and `AuthorizationMiddleware` — the
   structurally default-deny authorization gate, which runs in every
   environment including tests.
3. **Coordination and sessions**: two Valkey-backed stores, configured
   separately because their failure contracts are opposites (issue #855).
   `ValkeyCoordinationStore` fails open — flushing it degrades convergence, not
   correctness — while losing session storage logs every user out. Coordination
   reads `VALKEY_*`; sessions read `SESSION_VALKEY_*` and fall back wholesale to
   the coordination endpoint when unset, so they share one client unless the
   endpoints differ. Startup fails hard if either is missing or unreachable.
   Under `.testing`: `InMemoryCoordinationStore` + Fluent sessions. Session keys
   carry an idle TTL (`SESSION_TTL_SECONDS`, default 7 days) that every read
   slides, and the driver skips the write-back when a request left the session
   data unchanged.
4. Secrets encryption, registry client, WebAuthn, Postgres (with TLS), then
   ~154 ordered migrations, applied by `SchemaMigrator` (**not**
   `autoMigrate()`). Migrations run at startup; there is no separate migrate
   step, which means every replica of a rolling upgrade enters this phase at
   once — see "Model and migration conventions" for how that is made safe
   (STR-183). `STRATO_RUN_MIGRATIONS=false` turns a replica into a verifier: it
   refuses to boot if anything is unapplied rather than migrating itself.
   Both paths reject applied migration names outside this binary's registered
   history before readiness opens; see the applied-catalog contract below.
5. Post-migration convergence: the Cedar policy set is compiled at its
   current version and stored secrets are re-encrypted. Grant completeness is
   a schema-migration invariant; startup does not scan membership relations to
   repair `role_bindings`.
6. Scheduler registration (`app.useScheduler`), SPIRE configuration, OTel
   bootstrap, and lifecycle handlers (agent heartbeat monitor, hourly audit
   retention, SSF polling).

Services are exposed via lazy accessors
(`Extensions/Application+LazyService.swift`): `app.scheduler`,
`app.coordination`, `app.agentService`, etc.

## Key services

The important ones to know when navigating `Services/`:

- **`AgentService`** (actor) — the socket owner: agent registration,
  heartbeats, message correlation, the sync/report entry points, and all
  periodic sweeps. `WebSocketManager` (same file) tracks which sockets this
  replica holds.
- **`DesiredStateAssembler`** (`app.desiredStateAssembler`) — assembles the
  full authoritative `DesiredStateMessage` for one agent straight from
  Postgres (VM/sandbox specs, network scope, security groups, floating IPs,
  registry material, agent-update payload, per-VM instance metadata). Pure
  assembly; when to sync and which socket carries it stay with `AgentService`.
- **`ObservedStateApplier`** (`app.observedStateApplier`) — folds an agent's
  `ObservedStateReport` into the database: observed status/generation, the
  convergence transitions, deletion-by-absence, guest info, reservation release,
  and the teardown verdicts described below. The connection half (decode,
  ownership check, agent-row refresh, per-agent ordering) stays with
  `AgentService`.
- **`ResourceMutation`** — accepts one asynchronous lifecycle mutation on a
  VM, sandbox or volume: controllers name a transition and a dispatch strategy,
  and it applies the desired-state change, stamps the convergence deadline,
  appends the attribution event and hands off to the agent, all in one
  transaction. It reaches agents through the `AgentDispatch` seam
  (`agentIsOnline`, `syncDesiredState`), which `AgentService` implements and
  tests replace with a fake. (This is what `ResourceOperationCoordinator` was;
  the coordinator went with the operations table in STR-152.)
- **`CoordinationService`** (actor) — the Valkey layer: agent presence keys,
  singleton sweep locks, placement reservations, image-download grants, and the
  fleet-wide desired-state doorbell. See [multi-replica](./multi-replica.md).
- **`ReplicaMessageBridge`** (actor, `app.replicaBridge`) — the cross-replica
  seam over `CoordinationService`: the broadcast doorbell and the subscription
  lifecycle. Delegates acting on a doorbell back to `AgentService` via
  `ReplicaBridgeDelegate`. See [multi-replica](./multi-replica.md).
- **`SchedulerService`** (actor) — placement decisions; see
  [scheduler](./scheduler.md).
- **`IPAMService`** — control-plane IP allocation (IPv4/IPv6) from a
  `LogicalNetwork`'s subnets, plus floating (external) IPv4 addresses from
  `FloatingIPPool` ranges (issue #344).
- **`QuotaEnforcementService`** — reserve/release quota against project,
  folder, and org at VM/sandbox create/delete.
- **`VMSpecBuilder` / `SandboxSpecBuilder`** — assemble the
  hypervisor-neutral specs sent to agents.
- **`VolumeService`**, **`ImageFetchService`/`ImageValidationService`**,
  **`ImageObjectStore`** (where image bytes live — filesystem or S3-compatible,
  selected by `IMAGE_STORAGE_BACKEND`; see `storage.md`),
  **`RegistryClientService`** (OCI tag resolution + pull tokens for sandboxes).
- **`DNSZoneService` / `DNSZoneAssembler`** — zone CRUD and network
  attachment, plus the on-demand derived ∪ authored assembly of a zone's
  contents (never stored); see [dns](./dns.md).
- **`ConsoleSessionManager` / `GuestExecSessionManager`** — bridge frontend
  WebSockets to the agent socket for consoles and VM/sandbox guest exec.
  `ConsoleSessionManager` carries both of a VM's consoles: the serial console
  upgrades in one step (`GET /api/vms/:id/console`), while the graphics console
  (issue #566) is minted and attached in two — `POST /api/vms/:id/console/vnc`
  returns a single-use session, and `GET …/console/vnc/:sessionID/attach`
  upgrades it. The split exists for error reporting: a display can be
  unavailable because the VM was created headless (409), because its agent is
  too old to realize one, or because its socket is held by another replica
  (503), and each deserves a status code rather than an unexplained disconnect
  after the upgrade. Both directions of both consoles run through a serial
  pump, since a task-per-frame relay can transpose frames — merely ugly on a
  terminal, unrecoverable for RFB. Output toward the browser is bounded
  (STR-330): each session may have 4 MiB or 1,024 frames handed to its
  WebSocket and not yet written, and all interactive sessions on a replica
  share 256 MiB and a ceiling of 1,024 sessions. A browser that stops reading
  or whose socket fails ends its session — the agent stream is closed and the
  session unregistered — rather than moving the agent's backlog into the
  replica; bytes are never dropped from a live stream. Every close the
  server starts (overflow, takeover, agent disconnect, exec exit) gives the
  browser 10 seconds to finish the close handshake before the channel is torn
  down, so a stalled tab cannot keep its queued writes and their budget. The
  serial console has one owner per VM: a new serial session supersedes the
  previous one, whose browser gets a final `error:` line saying the console moved. Graphics
  viewers are not superseded, because QEMU multiplexes RFB clients.
- Identity/compliance: `WebAuthnService`, `OIDCIdentityService`,
  `AuditService`, `SSFService`, the `SCIM/` handlers, and the `SPIFFE/`
  services (SPIRE identity validation and registration).
- Hierarchy/reporting: `OrganizationAccessService` (the org list filter used
  by list endpoints), `HierarchyTreeBuilder` and friends,
  `QuotaUsageService`/`QuotaComplianceService`, `ProjectStatsService`.
- **`HierarchyMaintenanceService`** — backs the system-admin-only
  `GET /api/hierarchy/validate` and `POST /api/hierarchy/repair`. The org tree
  is stored twice: as relational parent links and as the materialized `path` /
  `depth` each folder and project carries. The links are the source of truth
  (authorization walks them), so validation re-derives every path from them and
  reports the rows that disagree, plus parent cycles and missing parents;
  `repairOptions.rebuildPaths` rewrites what it found. Drift is otherwise
  invisible — a folder move that rewrote only descendant *folders* left the
  projects beneath naming an ancestor they no longer had (STR-114).

## Request lifecycle: `POST /api/vms`

The canonical mutation path (`Controllers/VMController.swift`):

1. **Middleware** authenticates (session or API key) and
   `AuthorizationMiddleware` — structurally default-deny; every route is
   classified public / login-only / resource-mapped / handler-checked, and
   an unclassified route fails boot — evaluates the method/path-derived
   check for `/api/vms` through the Cedar evaluator (public paths like
   `/health`, `/auth/*`, `/agent/ws`, and image download URLs —
   authenticated in-handler by agent SVID or user session — are
   allowlisted; system admins are allowed by a tier-1 policy inside the
   evaluator, not a bypass).
2. The handler validates the request: image must be `.ready` and readable,
   the user needs create rights on the project (checked via `req.can` /
   `req.authorize` against the evaluator; org membership alone is not
   enough), environment and network selections are checked.
3. **One transaction** (with constraint-failure retry for IPAM races):
   quota reservation → VM row → `setDesiredStatus(.shutdown)` (bumps
   `generation`) → the convergence deadline → NIC rows with IPAM-allocated
   addresses → a **`ResourceEvent`** row (the append-only attribution record)
   → the creator's role binding on the new VM (`RoleBindingService.grant` — an
   explicit, revocable grant, transactional with the resource it protects).
   The desired-state change, the event, and the grant commit atomically.
4. The handler returns **202 Accepted** with
   `{resource, targetGeneration, mutationId}`; the client refetches the VM
   until its `conditions` say it converged.
5. The rest happens off-request on `app.backgroundTasks`: scheduling,
   placement, and a desired-state sync to the chosen agent.

Lifecycle verbs (start/stop/pause/resume/delete) follow the same shape through
`ResourceMutation.accept(...)`, which then drives a dispatch strategy in the
background. For the state-sync strategy that is the `AgentDispatch` seam's
`syncDesiredState(agentId:)`: ring the local and broadcast desired-state
doorbells so whichever replica holds the agent's parked poll wakes it. A lost
doorbell is harmless but not instantly repaired: the agent omits
`If-None-Match` on its own full-refetch interval (jittered from 240–300 seconds
by default), and that unconditional request must receive the complete current state. Each server
poll samples a hold window at 80–100% of its configured ceiling (45 seconds
maximum). Doorbells reuse that deadline, preserving parking and assembly limits;
initial, stale-validator and unconditional payloads are still served immediately.

There is **no double-submit `409`** on these verbs (STR-147). Desired state is
level-triggered, so two overlapping writes leave the last one standing and the
agent converges on it — which is what a user pressing "stop" during a slow
start actually wants.

Overlap is *serialized*, not merely tolerated. A route handler loads its
resource before the request's transaction opens and later saves the whole row,
so `accept` starts by locking the row and re-reading the columns the
reconciliation loop owns (`ConvergingResource.adoptReconciliationState`).
Without that, the mutation's stale snapshot would be written back over whatever
committed in between: `observedGeneration` would go *backwards*, un-converging
a client that was already satisfied, a `hypervisorId` the scheduler had just
assigned would be nulled, and a racing mutation's generation bump would be
silently dropped while its `202` had promised that generation. Guest telemetry
(qga view, balloon stats, exit code) is deliberately left out of the refresh:
it is re-reported on every agent poll and heals itself. The resize path
recomputes its quota delta against the committed sizing under the same lock.

`PUT /api/vms/:id` is the same shape once it touches sizing (issue #568).
vCPU growth and memory changes on a **running** VM are validated against the
`maxCpu`/`maxMemory` ceilings the VM was started with (`422` naming the restart
otherwise), reserved against quota as a *delta*, then written with a generation
bump — desired status unchanged, since a resize is a spec change, not a
power-state change — and answered `202` with the VM and its new target
generation. A vCPU shrink from confirmed live sizing is a `422` before quota or
generation moves: live vCPU unplug is not supported, so the caller must stop the
VM, resize it, and start it again. A smaller target can still supersede a pending
growth request under the level-triggered last-writer-wins contract. If the live
runtime races ahead of its report, the agent refuses the resulting shrink rather
than advancing convergence. On a **stopped** VM the new
sizing (and the ceilings) is persisted and answered `200`, but it is not yet
converged. The control plane sends the new generation to the placed agent. For
a QEMU vCPU shrink, the agent must update the persistent libvirt definition
before it acknowledges that generation or starts the VM. Quota accounting
always follows the *current* sizing, never the ceiling: reserving to the maximum
would strand capacity the VM may never use, and the scheduler's placement
figures are the same current values.

The same endpoint carries `balloonTarget` (issue #567 phase 2), the memory an
operator will hold the guest to. It is deliberately *not* a quota movement:
ballooning reclaims opportunistically, the grant stays committed, and the
guest takes it all back the moment the target is cleared — so only the
generation bump is shared with a real resize. The
field is doubly optional on the wire: omitting it leaves the current target
alone, while an explicit `null` clears it. Bounds are `<= memory` (a balloon
can only take memory away; growing a guest is `memory`) and a 128 MiB floor,
the point where an over-aggressive target stops being reclaim and starts being

**Mutations settle from observed state, not from the HTTP request.** The
answer lives on the resource, as a `conditions` block
(`Models/ResourceConditions.swift`, STR-142) — converged / targetGeneration /
observedGeneration / phase / degraded. Nothing stores it: `converged` is
`observedGeneration >= generation ∧ desiredStatus.isSatisfied(by: status) ∧
failedGeneration ≠ generation`, and `phase`/`degraded` read the
`convergence_phase` / `last_error` / `failed_generation` columns that
`ObservedStateApplier` mirrors from each report (clearing them when an attempt
finally succeeds). VM and Sandbox also persist `last_error_at`, stamped only
when the error/generation pair changes and exposed as
`degraded.lastErrorAt`. A client refetches the resource: done is `converged` at or
past its `targetGeneration`; failed is a `degraded` whose `sinceGeneration`
equals it.

That third clause is what makes the two answers **mutually exclusive**
(STR-191). Without it both could hold at once whenever one work item applies a
generation and a later item at the same generation fails. `converged` is
derived *from* the assigned `degraded` rather than alongside it, so the
exclusion is structural. Stopped vCPU shrink additionally prevents this state
by applying the persistent resize before boot and advancing the generation only
after that resize succeeds (STR-248).

The same derivation answers both readers. `conditions.converged` is what a
client polls and `isConverged` is what the reconciliation paths read — the
convergence webhook edge, the stuck sweep — and since STR-191 the second is
literally the first, supplied by one protocol extension
(`ConvergenceDerived`) over a per-family `desiredSatisfied`. They were six
`conditions` properties and four `isConverged` bodies before, with doc comments
asserting they could not disagree; they had already drifted. The one deliberate
exception is `Volume.bytesAtRest`, which `canSnapshot`/`canClone` read instead:
those verbs need "nothing is mid-write", not "the last change landed", and a
volume whose resize failed has nothing to clear its `failed_generation`.

**Both outcomes are transitions, and both commit in one transaction**
(`ResourceConvergence.recordSuccess` / `recordFailure`). The write that closes
a transition is also the write that stops it being detected again —
`convergence_deadline` going nil, or `failed_generation` reaching `generation`
— so it has to commit with the `operation.completed`/`operation.failed` outbox
row or not at all. Committing the guard alone would lose the event permanently,
since nothing re-enters; on the failure side it is worse, because
`resolveForStuckOperation` would never run and the unachieved intent would
replay on every sync with the user told nothing. That is also why
`ObservedStateApplier` defers its own row save into those calls rather than
committing the agent's mirrored `failed_generation` first.

That mutation verdict path is gated by `convergence_deadline`. A current-
generation failure with a deadline retains the existing failure semantics:
realign unachieved desired state and emit `operation.failed`. Without a
deadline it is a steady-state repair failure, so the applier persists the
observed status, error and timestamp but leaves desired status and generation
unchanged and emits no mutation outcome. The agent can therefore recover at
the same generation instead of having the control plane silently withdraw the
intent it was repairing (STR-123).

**The stuck-convergence sweep** is the backstop. Every accepted mutation stamps
`convergence_deadline = max(existing, now + budget(kind))` — a *deadline*
rather than a `lastMutationKind`, so a reboot issued during a slow create can
never shorten the create's runway, and the sweep needs no kind lookup at all.
Past the deadline the resource is marked `degraded` and its unachieved intent
realigned with observed reality. Unlike the operation sweep it replaced, it
runs **lock-free on every replica**: the write is idempotent and convergent,
and clearing the deadline is a conditional `UPDATE` that exactly one pass wins,
so the completion webhook still fires once.

**The steady-state divergence sweep** is the no-mutation counterpart
(STR-123). Every heartbeat-monitor tick counts VMs and sandboxes with no
deadline, a non-absent desired state, an acknowledged generation, and an
unsatisfied observed status lasting at least 15 minutes. It records
`strato_diverged_workloads{kind="vm|sandbox"}` including zeros. A nullable
`divergence_detected_at` marker is claimed with a conditional PostgreSQL
`UPDATE`, so every replica may sweep while only one logs the warning for an
episode. A successful convergence or a new observed-status episode clears the
marker. The sweep does not emit a webhook or bump the generation.

**Volumes run on the same flow** (STR-148, ADR 0001 stage 5). `Volume` is a
`ConvergingResource` and a `FinalizableResource` like `VM` and `Sandbox`, with
the same generation pair, `conditions` block, `convergence_deadline` and
finalizer list, so `ResourceMutation`, the stuck-convergence sweep and the
operations façade work on one without a new branch. Create/delete/attach/
detach/resize/clone all answer `202`; the six imperative agent messages behind
them are gone, and with them `VolumeService`'s await-response dispatch, its
per-verb RPC timeouts, and the status-and-timestamp sweep that used to guess
which transitional status had been abandoned.

Two volume-specific notes. `VolumeStatus` is now purely *observed* — the
control plane never writes `attaching`/`detaching`/`resizing`/`cloning`, and
`ObservedStateApplier` derives the status from what the agent reports about the
bytes and the attachment. And `resolveForStuckOperation` reverts a failed
*attachment* but deliberately not a failed *size*: an unachieved attach left in
place replays destructively on every later sync, while the control plane does
not know what size the agent actually realized, and a desired size larger than
reality is harmless to re-attempt under the agent's own retry backoff.

**Snapshot artifacts run on the same flow** (STR-150, ADR 0001 stage 8). All
three families — `VolumeSnapshot`, `VMSnapshot`, `SandboxSnapshot` — are
`ConvergingResource`s and `FinalizableResource`s with their own generation
pair, `conditions` block, deadline and finalizer list. Capture, delete and
export answer `202`; the seven imperative agent messages behind them are gone,
and with them the background RPC-and-verdict halves in all three controllers —
including the one that had to guess, after a lost response, whether a checkpoint
it could not see existed. `VMSnapshotService` and `SandboxSnapshotService`
survived that stage carrying restore alone, and were deleted outright in stage 9
when restore became a nonce (STR-151); nothing dispatches a snapshot verb now.

They stay three tables rather than one: three quota paths, three IAM node
types, and completion budgets that differ by an order of magnitude (a qcow2
overlay is seconds; a full-VM checkpoint is the guest's whole RAM at disk
speed). What they share is a shape, carried by `SnapshotArtifactResource` so
the assembler, the applier, the retention sweep and the finalizer reap are each
written once. `SnapshotArtifactMutation` is the accept side, and
`SnapshotRetentionSweep` the `ttlSecondsAfterFinished` answer durable artifact
objects need — see [storage](./storage.md#retention).

**No verb keeps an operation record any more.** The last three — VM reboot,
and VM/sandbox *restore* — converted in ADR stage 9 (STR-151). They held out
because they are genuinely *edges*: a reboot starts and ends `running`, and
"be at checkpoint C" stops being true the moment the guest resumes, so neither
has a desired status to express it. What converted them is the `kubectl rollout
restart` shape — an edge becomes a state once **how many times it was asked
for** is part of the state. `VM.requestReboot` and `requestRestore` bump a
monotonic nonce beside the ordinary generation; the agent applies it once
against a record it keeps in its own durable manifest, and the generation bump
carries the mutation through conditions, the stuck-convergence sweep and the
webhook with no branch of its own.

The admission checks moved with them: the endpoints refuse with `409` when
the VM is unplaced, its agent unknown, or a required backend capability is
not advertised — the failure mode they defend against is a request that would
otherwise be reported converged when nothing happened, since a
restart that never happened.

**The table itself is gone** (ADR stage 11, STR-152). With nothing constructing
a `ResourceOperation`, what remained — the model and its per-kind budgets,
`ResourceOperationCoordinator`, the cluster-singleton stuck-operation sweep and
its `lock:sweep:stuck_operations` lock, the transitional-status backstop, and
the generic pending-request apparatus in `AgentService` — was deleted along with
the cross-replica RPC bridge that carried the exchanges. The completion-budget
figures survive as `OperationResourceKind.completionBudgetSeconds(for:)`, read
once at accept time to stamp `convergence_deadline`. The one non-operation half
of the old sweep, releasing volumes left attached to a VM that no longer exists
(STR-129), moved to `sweepStrandedVolumeAttachments`.

**The operations API survives as a façade** (`Services/OperationFacade.swift`),
and is now nothing else. `GET /api/operations/:id` resolves the
`resource_events` row a mutation wrote and synthesizes the status from the
resource's conditions. A client written against the old contract keeps working;
nothing about the wire shape says which source answered, which is the point.

**Delete is the one mutation the resource cannot answer for.** Its success is
the resource ceasing to exist, and a polling client's `404` means deleted,
never-existed and not-authorized alike — a dangerous thing to build into a
client, since the failure mode is a UI reporting a successful delete for a
resource the caller simply cannot see. So the reap appends a *terminal*
`resource_events` row inside its claim transaction, and the façade answers
deletes off that positive record. The `mutationId` in the `202` is what a
client polls.

A delete's verdict is judged **only** by that evidence, never by the
resource's conditions — so a delete past its deadline reads `pending`, not
`failed`, however degraded the resource looks. A slow teardown (a large disk, a
finalizer participant waiting on a detach) is not a failed one, and the
alternative is telling a user their delete failed moments before the resource
disappears anyway. The deadline still degrades the *resource*, where an
operator can see why it is slow.

**Attribution outlives the resource** (ADR 0001 stage 2). Every mutation
appends a `resource_events` row in its own transaction: the acting principal (type *and* id, so it is not restricted to
users the way `resource_operations.user_id` is), the resource kind/id/name,
the mutation kind, the target generation, and the org/project it happened in.
Rows are never updated and never swept — there is no retention policy, because
an audit trail that admits edits is not one, and a `BEFORE UPDATE OR DELETE`
trigger enforces that rather than trusting every future caller. A `phase`
column splits the request from its outcome: `requested` on every row, and
`completed` on the one the finalizer reap appends for a delete.
`ResourceMutation.accept` covers every mutation except VM and sandbox
`create`, whose retrying transactions own their own inserts and so append
their own events.

**`DELETE` never removes a row; finalizers do** (STR-144, ADR 0001 stage 3).
A delete marks desired state `.absent` and stamps the resource's `finalizers`
list — the named cleanup participants its teardown owes (`agent.absent` for a
placed workload; nothing for one that never reached an agent). Each participant
clears its own token from wherever it actually runs, and
`ResourceFinalizerService.clear` reaps the row — external cleanup, IAM
bindings, the record, quota, placement reservation
(`FinalizableResource.reap`) — when the last token goes. The token is cleared
with a single `array_remove`, never a read-modify-write, so two participants on
two replicas cannot lose each other's update, and the reap claims the row
(`SELECT … FOR UPDATE`) inside its own transaction so exactly one of two racing
clears reports the removal. Clearing the token and reaping the row are two
commits: a crash in between leaves a terminating row with an empty list, which
the participant's next trigger reaps, since clearing an already-cleared token
still reaps an empty list. `agent.absent` re-triggers on every observed-state
report; the one-shot direct path and unattended expiry deletions have no such
trigger, so `sweepOrphanedTerminatingResources` (cluster-singleton, 60s budget)
is the universal backstop — and the reason a new participant does not have to
invent its own retry.

The only participant today is the observed-state applier's confirmation of
absence — the agent-confirmed tombstone dance, now expressed as one token among
a list. Offline or unplaced workloads take the direct path, which force-clears
`agent.absent` for the same reason it always deleted directly: a dead agent
must not make its workloads undeletable. That path reports back whether the row
is actually gone; when another participant still holds it, nothing terminal is
recorded, rather than telling the client a workload is deleted while its row is
standing. `ipam.release`, `dns.deregister`, and
`fip.release` are named in the ADR but **not stamped**: each is a database
cascade today (`vm_interface_addresses` CASCADE, zone contents derived on
demand and never stored, `floating_ips.interface_id` SET NULL), and a token for
work Postgres already does transactionally would trade an atomic cascade for an
eventually-consistent one. They become participants when they gain an effect
outside the row's transaction.

**Resource list endpoints page by default** (issue #700): every list (VMs,
sandboxes, volumes, networks, security groups, floating IPs/pools, agents,
enrollments, sites, users, images, snapshots, quotas) returns a
`PagedResponse` envelope — `items` plus `total`/`limit`/`offset` — with
`limit` defaulting to 50 and capped at 500 (`Extensions/ListPaging.swift`).
Handlers retain a deterministic sort (`createdAt` or `name`, `id` tiebreak)
and authorize before slicing, so `total` counts exactly the rows the caller
may read. VM and sandbox lists authorize lightweight candidate IDs, then load
NICs, addresses, enforcement and identities only for the selected page.
Volume lists authorize the candidate projects first, then count and page their
volumes in SQL before loading replicas. The other list families still slice
their authorized row sets in memory.

## The agent WebSocket (`/agent/ws`)

`Controllers/AgentWebSocketController.swift` + `Services/AgentService.swift`:

- 16 MiB max frame size (desired-state syncs carry every placement on the
  agent); frames arriving before auth completes are buffered (capped at
  4 MiB) and replayed once the agent is identified.
- **Hybrid post-quantum key exchange.** The Envoy listener terminating this
  socket prefers `X25519MLKEM768` (ML-KEM-768 + X25519). The control channel
  is the one surface with real "harvest now, decrypt later" exposure — an
  attacker who records handshakes today could decrypt them retroactively —
  so the key exchange is hardened even though the SVIDs authenticating it
  live only an hour. Agents offer the group by default from swift-nio-ssl
  2.37.1; it requires Envoy >= v1.39.0, and the curve list is configurable
  via `spire.envoy.tlsParams.ecdhCurves` in the Helm chart.
- **One auth path**: SPIFFE mTLS. The XFCC header is trusted only from the
  pod-local Envoy sidecar and the certificate is re-verified against the
  SPIRE trust bundle; the SVID's SPIFFE ID names the agent, and the `?name=`
  query parameter must match it. Site and organization scope come from the
  node's enrollment row rather than from any bearer credential — there is no
  token join, so an unattested agent simply cannot connect.
- **Agents are keyed by full SPIFFE ID, never by bare name.** The connection
  map, the Valkey presence key and console/exec session ownership all use
  `spiffe://<trust-domain>/agent/<name>` (`AgentIdentity.key`), and
  `agents`/`agent_enrollments` are unique on `(trust_domain, name)`. With one
  trust domain this is invisible; with a trust domain per organization
  ([per-org trust domains](#per-organization-trust-domains)) two tenants may
  each enroll an `agent-1`, and a name-keyed map would hand one org's socket
  the other's desired state. Bare names remain what logs and metric labels
  show.
- Message dispatch switches on the envelope type: registration, heartbeats,
  observed-state reports, console/exec/log frames (see
  [wire-protocol](./wire-protocol.md) for the catalog). There is no arm for
  `success`/`error`: nothing correlates them since STR-152, and the agent
  stopped sending them at the same change.
- **Sync assembly** (`DesiredStateAssembler.assemble`) reads the
  authoritative set straight from Postgres — VMs with volumes/NICs/image
  artifacts (download URLs are mTLS-authenticated relative paths, so nothing
  expires or gets re-signed), sandboxes with pull credentials, and the
  logical networks in the agent's assembly scope — into one
  `DesiredStateMessage`. Each VM also carries the `InstanceMetadata` its
  link-local metadata service serves (hostname, project/environment, the
  site/agent placement keys, per-NIC addressing, SSH keys, user data), built
  from rows the assembly already loaded and omitted for pre-v26 agents. It
  costs no extra query per VM by design: assembly runs for every agent on
  every sync, so a per-VM read here is a fleet-wide load multiplier.
- **Observed-state ingestion** chains per-agent tasks so reports apply in
  send order; `ObservedStateApplier.apply` updates observed
  status/generation, settles convergence (success or failure, with the
  completion webhook in the same transaction), and confirms deletions by
  absence from the report.
- **Authorizing a teardown** (STR-98). An agent that holds a workload no sync
  listed reports it rather than destroying it, and the applier decides once,
  recording the verdict in `agent_workload_claims`:
  - no record ⇒ `tombstoned`, at a generation above whatever the agent last
    applied. `DesiredStateAssembler` reads those rows back out as the sync's
    `tombstones`, so an authorized teardown is the only kind there is.
  - a record on this agent ⇒ `held`. The *sync* is the bug; teardown is
    refused permanently, logged at `error`, and counted
    (`strato_workload_teardowns_withheld_total`).
  - a record on another agent ⇒ `held` too, tagged with that agent's id. This
    is the node-re-enrolled case, and it is what
    `POST /api/agents/:id/actions/adopt-workloads` consumes: it re-points only
    workloads the target agent both reports holding and the source still
    owns, so a re-identified node's VMs move without anything being
    destroyed or invented.
  Claims retire themselves when the agent stops reporting the workload, or
  when its record comes back before the teardown converges.
- **Deleting a container of workloads refuses rather than cascading.**
  `vms.project_id` is `ON DELETE RESTRICT`, so neither `DELETE /api/projects/:id`
  nor `DELETE /api/organizations/:id` can hard-delete a live VM row by cascade —
  both pre-check and both map the database's refusal onto a 409. Deleting an
  organization whose projects still hold VMs or sandboxes used to succeed; it
  now returns 409 naming the projects that block it.

## Per-organization trust domains

Each organization is getting its own SPIFFE trust domain — and therefore its own
SPIRE server — federated with the platform trust domain that holds the control
plane's identities (umbrella issue #600). The trust boundary follows the org,
not the site, so a compromised CA blast-radiuses to one tenant and org deletion
becomes CA destruction.

**Currently shipped, and dormant behind `SPIRE_ORG_TRUST_DOMAINS_ENABLED`
(default off):**

- **`org_trust_domains`** (`Models/OrgTrustDomain.swift`) — one row per org:
  the immutable domain string (`org-<shortid>.<platform-td>`, derived once from
  the org UUID), a lifecycle `phase`, `generation`/`observed_generation`, the
  server/bundle/node addresses, the cached `org_bundle_pem`, federation
  checkpoints, and a `deleted_at` tombstone. The row deliberately carries **no
  foreign key** to `organizations` and is not Fluent-soft-deletable: a
  `deleting` row is the instruction to destroy the org's CA and must outlive —
  and stay findable after — the organization it names.
- **`SPIREService` holds a trust-domain-keyed bundle map, never a union.**
  `validateCertificate` reads the leaf's SPIFFE ID *first*, uses its trust
  domain to select that domain's roots, and verifies against those alone.
  Verifying against a union would let any org's CA mint an identity in any
  other org's domain, which is exactly what per-org domains exist to prevent.
  It returns a `ValidatedSPIFFEIdentity { identity, organizationID? }`, threaded
  through `AgentMTLSAuthenticator` to the agent WebSocket and the image /
  snapshot download routes.
- **Org resolution is a registry lookup that scopes a Cedar principal, never an
  authorization claim** (see [iam](./iam.md), issue #491). The trust domain says
  whose CA vouched for the identity; the decision is still Cedar's. At
  registration it only supplies the owning scope when the enrollment carries
  none, and refuses a node whose enrollment scope belongs to a different org
  than its CA.
- **Organization lifecycle hooks** (`Services/SPIFFE/OrgTrustDomainProvisioning.swift`)
  claim the domain inside the org-create transaction and mark it `deleting` inside
  the org-delete transaction. Only the claim is flag-gated; teardown is not, so
  an organization created with the flag on and deleted with it off still records
  the intent to destroy its CA rather than orphaning the row.

- **Enrollment resolves to the owning org's SPIRE instance**
  (`Services/SPIFFE/OrgSPIREClientRegistry.swift`, issue #615).
  `AgentController.createEnrollment` asks the registry which instance owns the
  enrollment scope's organization; a folder-scoped enrollment resolves to its
  root org, because a folder has no CA of its own. A ready domain (`active`
  *and* holding a cached bundle — the same gate `SPIREService` verifies
  against) provisions against that org's own server, with the workload entry
  carrying `federatesWith: [platform-td]` so the node's Workload API hands the
  agent the platform roots it needs to verify the control plane at all. The
  bootstrap command then names the org's node-attestation address and passes
  `--control-plane-spiffe-id` explicitly, since an org-domain agent cannot
  derive `spiffe://<platform-td>/control-plane` from its own domain.
  - Organizations whose domain is not ready yet fall back to the platform
    domain while `SPIRE_LEGACY_ENROLLMENTS` is not `false` (the default), which
    is what keeps enrollment working for every org the reconciler has yet to
    reach. Setting it to `false` makes "no new platform-domain agents"
    enforceable (phase 7).
  - **Deprovisioning resolves by trust domain, not by current organization.**
    The enrollment/agent row records the domain that was actually provisioned,
    while an agent's org can be reassigned afterwards — resolving a revocation
    by scope would aim at the wrong server, delete nothing, and report success.
    It also ignores the feature flag and accepts any phase: entries issued
    while the flag was on must stay revocable after it is switched off, and a
    domain being torn down is exactly when its entries most need removing.

Provisioning the SPIRE instances, establishing federation and caching bundles is
the reconciler's job and has not shipped yet (issue #614); until it does, no row
ever reaches `active`, so the enrollment path above always takes the platform
fallback.

## Background work

A single heartbeat-monitor loop in `AgentService` (30s tick, injectable for
tests) runs, per tick: stale-agent detection (60s threshold, skipped when a
live Valkey presence key exists), pub/sub subscription re-arming, and seven
sweeps — live migration deadlines (STR-13), stuck convergence (STR-147),
steady-state divergence (STR-123), stranded volume attachments (STR-129), orphaned terminating resources
(STR-144), expired sandboxes (TTL + retention reaping), and agent auto-update
rollout.

Most sweeps take singleton locks via `app.coordination.acquireSweepLock(...)`
(Valkey `SET NX EX`, 25s TTL, never explicitly released — the TTL expiring
is the release). Locking fails open: the sweeps are idempotent, so a
duplicate pass beats no pass.

The stuck-**convergence** sweep takes no lock at all (STR-147). Its verdict is
computed from the row and written idempotently, so replicas cannot disagree,
and the one non-idempotent effect — the completion webhook — is claimed by a
conditional `UPDATE` on the convergence deadline. That is the ADR 0001
multi-replica argument in miniature: coordination demoted from a correctness
dependency to a latency optimization.

The live migration sweep takes no lock either: it changes a migration only
under that row's lock, so a second replica finds nothing left to do.

The steady-state divergence sweep is also replica-local and lock-free. Its
level-triggered count is harmless to repeat, and its only edge-triggered
effect — the warning — is claimed through `divergence_detected_at` on the row.

Fire-and-forget work must go through `app.backgroundTasks.spawn { ... }`
(`Services/BackgroundTaskRegistry.swift`) — shutdown drains the registry so
in-flight DB writes finish before Fluent tears down its pools. This is also
what makes the test harness safe.

## Moving a running VM (STR-13)

`LiveMigration/` holds the control plane's half of
[ADR 0015](../adr/0015-agents-migrate-vms-directly.md). `POST
/api/vms/:id/migrate` checks the VM, lets the scheduler choose among the
suitable agents, reserves the VM's size there and writes a `vm_migrations` row.
Everything after that is a function of what the two agents have reported:

| Status | Meaning | Source is told | Target is told |
| --- | --- | --- | --- |
| `running` | The transfer is under way | `RUN` | `RUN` |
| `cancelling` | A user or the deadline ended it; nobody knows the outcome yet | `CANCEL` | `CANCEL` |
| `completing` | The target reported `ARRIVED` and owns the VM | `RELEASE_SOURCE` | `RUN` |
| `reverting` | The target has none, or the source never handed over | `KEEP_SOURCE` | `CANCEL` |

`succeeded`, `failed` and `cancelled` are final. `VMMigration.advance` is the
only place that decides, and `VMMigrationService.apply` moves `hypervisorId` and
the volumes' owner in the transaction that records `ARRIVED`.

While a migration is active, `VMMigrationFreeze` keeps the rest of the control
plane off the VM: `ObservedStateApplier` ignores what either agent reports about
it and its volumes, the inventory guard does not count it, what is left on the
source is not claimed as a stray workload, and `ResourceMutation.accept` and
volume attachment answer `409`. An agent with an unfinished migration can't be
deregistered, adopted from or moved to another site.

## Model and migration conventions

- Fluent models: `final class X: Model, @unchecked Sendable`, snake_case
  columns, UUID IDs.
- VM and Sandbox carry the reconciliation quartet: observed `status`,
  `desiredStatus`, `generation`, `observedGeneration`, with helpers
  `setDesiredStatus` (bumps generation), `isConverged`, and
  `revertDesiredToObserved()` (called when a mutation fails so unachieved
  intent doesn't replay). Alongside it they mirror the agent's reported
  convergence progress — `convergencePhase`, `lastError`, `failedGeneration`
  and `lastErrorAt` — which the report and mutation-failure paths write and the
  `conditions` projection reads. `convergenceDeadline` distinguishes an
  outstanding mutation from steady-state repair, and
  `divergenceDetectedAt` claims sustained-divergence warning episodes.
- `ResourceEvent` is foreign-key-free on *every* id it carries, since the audit
  row has to outlive both the resource it names and the principal that acted.
  It inherited the pattern from the retired `resource_operations` table, whose
  `resource_id` had to survive the row a delete removed for the same reason.
- Migrations target Postgres (raw-SQL backfills gated on `as? SQLDatabase`),
  and never query live models in a migration — snapshot the columns in a
  private model instead. Migration ordering in `configure.swift` matters when
  models select newly added columns.
- **Startup waits for Postgres** (`DatabaseStartupWait.swift`) for up to
  `STRATO_DATABASE_STARTUP_TIMEOUT_SECONDS`, default 30, before the migration
  phase. Docker ignores `depends_on` after a reboot, so the control plane often
  starts first. Only failures that waiting can fix are retried: a wrong password
  or a missing database still stops startup at once. This wait and the migration
  lock's timeout below share the Helm chart's startup-probe budget.
- **The migration phase is `SchemaMigrator`, not `app.autoMigrate()`**
  (`SchemaMigrator.swift`, STR-183). Fluent's own migrator takes no lock and
  wraps no transaction around a migration and the `_fluent_migrations` row that
  records it, which is fine for one process and wrong for the supported
  multi-replica deployment: concurrent boots race the same migration, and a
  crash between the DDL and the log row leaves a half-state *no later boot can
  get past* — every one recomputes the migration as unapplied, re-runs it, and
  exits on `already exists`. Two properties fix that, and both follow from doing
  the whole phase on one **pinned** connection (`db.withConnection`):
  - A session-scoped lock in the typed `schema_migration` advisory namespace,
    taken by polling PostgreSQL's non-blocking lock form against a deadline
    (`STRATO_MIGRATION_LOCK_TIMEOUT_SECONDS`, default 240) so a wedged migration
    on another replica is named rather than waited on forever. The four-minute
    default stays inside the Helm chart's five-minute startup-probe budget; keep
    those settings coupled when overriding either one. It cannot be the
    transaction-scoped lock form `IPAMService`/`QuotaEnforcementService` use —
    the phase is many transactions, so that lock would release at the first
    statement boundary. `AdvisoryLock` owns the documented two-`int4` keyspace,
    bounded wait, checked release, metrics, and critical cleanup diagnostics.
    A losing replica waits, then finds nothing unapplied.
  - Each migration's `prepare` and its `MigrationLog` row commit **together**.
    Two traps live here. `connection.transaction { … }` is a silent no-op on a
    pinned connection — fluent-postgres-driver's `withConnection` hands back a
    database flagged `inTransaction: true` without issuing a `BEGIN` — so the
    transaction is opened through `TransactionControlDatabase`. And pinning is
    what keeps the connection budget at one: a migrator drawing its own
    connections while the lock sat on a pinned one would need a pool of ≥2 *per
    event loop*, and Vapor's Postgres pool defaults to exactly 1.
- **Applied-catalog compatibility (STR-323)**: this binary supports
  the migration names registered by `Application.registerMigrations()` in
  `Bootstrap/DatabaseBootstrap.swift`: the frozen `CurrentSchemaBaseline` plus
  its registered forward migrations, together with explicitly reviewed retired
  data-only migration records.
  `App.BackfillNetworkQuotaAccounting` is the sole retired record currently
  supported. Its implementation in `87b79418` refreshed cached quota counters
  and performed no DDL; `da964334` removed its executable registration. The
  current admission paths resync counters before quota decisions. Recognizing
  this exact applied name preserves completed history without replaying its
  backfill, rewriting its log row, or registering it as pending on fresh
  databases. Other names, including similarly prefixed names, remain unknown.
  Both startup paths compare every `_fluent_migrations` name against that
  history before applying pending migrations or opening readiness. An unknown
  applied name is an unsupported catalog, even if its change looks additive;
  migration batch numbers and name ordering are not schema versions. Diagnostics
  name the unsupported entries and direct operators to a build that supports
  them. Known but unapplied migrations remain a separate error when
  `STRATO_RUN_MIGRATIONS=false`.
  Fresh databases can boot with migrations enabled. A catalog containing only
  supported applied entries can advance through known pending migrations; with
  migrations disabled, all registered migrations must already be applied.
  The STR-234 baseline still requires a fresh database at its cutover; this check
  does not make pre-baseline history eligible for an in-place upgrade.
  After an upgrade, rollback to a binary missing an applied migration is refused.
  Restore a compatible database backup with its matching build, or run a build
  supporting the applied history. Do not delete migration log rows to bypass the
  gate: that neither reverts schema changes nor establishes compatibility.
  This contract checks recorded migration history, not arbitrary schema drift,
  and does not establish safe concurrent serving by different binary versions.
- `UntransactedMigration` is the documented opt-out, for the one case Postgres
  forbids in a transaction block: `CREATE INDEX CONCURRENTLY`. No production
  migration conforms today. Opting out gives back the crash window above, so
  such a migration must be written to be re-runnable (`IF NOT EXISTS`, no
  read-then-write over live rows).

## Testing

The suite runs against Postgres — the engine production uses — both
locally (any reachable server via `DATABASE_*` env vars) and in CI.

The harness (`Tests/AppTestSupport/TestUtilities.swift`) migrates **once per
test process into a template database, then clones per test** with
`CREATE DATABASE ... TEMPLATE ...`; each of the four test bundles is its own
process, so each builds its own pid-named template. `withApp { app in ... }`
boots via `configure()` against the pre-migrated clone and tears down with
`shutdownForTesting()`, which drops the clone.

The fixtures are `package` rather than `internal` because `AppTestSupport` is
a separate module: it `@testable import`s `App` and re-exports App's internal
types at package visibility, which is legal only within one package.
`BaseTestCase` is the exception — `package` classes cannot be subclassed
across modules — so it stays in `AppIdentityTests` with the suites that
inherit from it.

Authorization tests run through the **real** `AuthorizationMiddleware` and
the real Cedar evaluator against `role_bindings` rows the tests create —
there is no permissive mock in front of the decision path, so both allow and
deny paths are exercised exactly as in production. Sweeps are `internal` rather than
`private` specifically so tests can drive a pass directly, and the heartbeat
interval is injectable. `TestDataBuilder` creates users/orgs/projects/VMs/
sandboxes; migration up/down coverage lives in `MigrationRoundTripTests`.

### Observed-inventory blast-radius guard (#1428)

The authenticated observed-report ingress verifies inventory against currently
placed rows before applying any report effects. It does not rely on the agent's
`manifestStatus` being truthful or present. The first authoritative inventory of
each connection's workloads, volumes, and snapshots may not confirm destructive
absence; later reports may not omit more than both the configured resource floor
(default 3) and percentage of established/terminating placed resources (default
25%). These limits apply independently to each authoritative section and to the
combined inventory: healthy workloads cannot mask missing snapshots, and combined
loss cannot evade the guard by staying below each section’s resource floor.
Only omissions that would remove a finalizer/replica or move an established
resource to error count; pending creates are not treated as loss and cannot dilute
the denominator. Nil volume/snapshot sections are no opinion and neither establish
a baseline nor dilute the denominator.

An omission the agent explains is not a loss. `confirmedAbsences` lists the
deletions the agent was asked for and has finished, or found already done
(STR-386). The guard drops a row from both sides of its count when that row is
terminating and the confirmation covers its current generation. A confirmation
for a live row, an older generation, or another resource kind changes nothing.
Without this, an agent that restarted between finishing a teardown and reporting
it stayed quarantined: it had nothing left to delete, so every later report was
the same refused first inventory. The baseline report right after such a restart
is still refused, because the agent has not yet seen what it was asked to delete.
Its report after the first desired-state sync clears the condition. Agents older
than this field behave as before.

A confirmation is only as good as the agent's inventory. If every volume on a
host is being deleted while its volume disk is unmounted, the agent finds them
gone and says so, and their rows are removed. When the disk returns, the agent
reports those volumes as unrecognized and the control plane tombstones them. One
live volume on the same disk is enough to refuse the whole report instead.

A refused report changes no workload, volume, snapshot, network, or placement
reservation state. The reason is persisted in the agent's existing inventory
condition (`manifestInventoryComplete=false`, `manifestStatusReason`), logged,
and measured by `strato_agent_observed_inventory_refused{agent}`. Available
capacity stays zero across heartbeats and reconnects while the condition stands.
The acceptance baseline is local to the socket-owning replica; registration and
replica restart require a new baseline. PostgreSQL stores the session generation
in `agents.inventory_session_id`. Registration and report application take the
same per-agent session advisory lock, with report reads and transactions using
its pinned connection. A successor on any replica rotates the generation only
after an active predecessor report drains; later predecessor reports fail closed
before updating capacity or inventory. Valkey route changes do not grant inventory
write authority. Delayed disconnects revoke only their own generation. A refused report never spends that
baseline. Session replacement and removal share the report-application queue:
they drain the complete preceding report, including its destructive transactions,
before resetting the baseline. Reports capture their session when enqueued, so
queued predecessor inventory cannot establish the successor’s baseline.

Restoring a complete report clears the condition. For independently verified loss
or a deliberate bulk drain, an operator may temporarily set
`OBSERVED_INVENTORY_ALLOW_BULK_LOSS=true`; return it to false afterward. This does
not override an agent's explicit incomplete-manifest signal. The limit knobs are
`OBSERVED_INVENTORY_MINIMUM_RESOURCES` (nonnegative) and
`OBSERVED_INVENTORY_PERCENT_OF_PLACED` (0–100). Compose forwards these variables;
Helm accepts them through `extraEnv`. The nullable session-generation migration is reversible; no wire change is needed.
All socket-serving replicas must run the fencing build before relying on this
guarantee: older control planes do not participate in its lock protocol.

This guard preserves `agent.absent` finalizers before the reap path can release
data-volume associations or cascade away VM interfaces/checkpoints. It also runs
before observed-volume absence can delete replica records. Physical OVN/RBD
cleanup remains owned by agent convergence, which a missing-manifest agent
quarantines; no speculative detach or port cleanup is introduced here.

### VM exec from the CLI

`strato vm exec <vm-id> -- <command> [args...]` mints through the generated
`createVMExecSession` operation, then uses the same `GuestExecSessionClient`
as sandbox exec/attach. Omitting the command selects `/bin/sh`. With terminal
stdin and stdout, exec enters raw mode, requests a PTY, and forwards terminal
size changes. `--no-tty` disables PTY allocation; `--tty` requires terminal
stdin and stdout. Redirected I/O selects multiplexed output, preserves stdout
and stderr separately, forwards stdin EOF, and returns the remote exit code.
Stdin is forwarded in both modes, including terminal stdin with `--no-tty`;
EOF is sent only when local stdin closes. Use an explicit shell, such as
`-- sh -c 'cat | wc -l'`, for guest-side pipes.

Both mint and attach authorize `vm:exec`; this path never uses the recorded
`actions/run` endpoint or its separate `vm:runCommand` permission. Server
refusals retain their reasons for stopped VMs, disabled guest agents, missing
hypervisor support, and authorization failures. An unreachable guest agent
or a disconnect after attach is reported as a session error. Only the initial
replica-local attachment is retried; a started process is never replayed.
Cancellation and termination signals close the socket and restore terminal
settings, including externally delivered SIGINT. Typed Ctrl-C in a raw PTY
is forwarded as guest input.

## Guest configuration controls (STR-92)

`VM.guestConfig` persists the validated STR-90 shared model as optional JSON.
`StoredGuestConfig` keeps the same JSON encoding but redacts diagnostic
stringification, including Fluent/SQLKit bound-value debug logging. Desired-state
assembly projects this intent onto `DesiredVMState.guestConfig`; ordinary VM
responses do not expose file contents.

The dedicated GET/PUT `/api/vms/:vmID/guest-config` routes require the deliberate
`vm:configureGuest` action. PUT accepts `{guestConfig: ...}`; explicit null or an
empty configuration withdraws management without reversing guest changes.
Unknown envelope/model fields, duplicate identities, unsafe paths and bounded
size violations are rejected using the shared validator, with rule-based errors
that omit caller values.

`VMGuestConfigMutation` compares normalized arrays under the VM row lock and
refreshes prior intent along with reconciliation bookkeeping. A semantic change
increments the enclosing VM generation and atomically records a `guest_config`
resource event, a convergence deadline and any idempotency claim, then dispatches
a desired-state doorbell. An unchanged request returns the VM without incrementing
generation or creating an event; it does not imply convergence. Raw config
contents are omitted from audit events and generic status responses.

`StoredGuestConfigEvidence` persists the STR-91 shared observation, reporting
placement, control-plane receipt timestamp and current availability as redacted
JSON. The observed-state applier validates current generation/managed identities
under the existing placement lock and also compares file content hashes before
accepting success. Missing/invalid reports retain last-known facts but withdraw
current proof. Same-generation guest failure remains terminal across reloads;
only an explicit newer generation can retry it. File identity/content and
normalized sysctl facts compare as UTF-8 bytes, preserving Linux path/hash
semantics instead of Swift canonical Unicode equality.

The VM also retains a terminal guest failure generation when a channel failure
prevents any read-back, attributed by the agent to the guest convergence step.
Host failures preserve their original diagnostic and do not stamp a guest failure.
The terminal guest generation is projected back into desired state (wire v71),
so an agent restart cannot replay that generation. This creates no observed item facts. Guest request
completion/failure is appended to the existing resource event ledger, with the
requested intent generation. The first realization's actual VM generation is
retained separately: a failure at that same generation overrides completion,
while a later unrelated VM goal cannot rewrite the completed request. Explicit
retry creates another request; the earlier failure remains failed. Operation
history resolves these outcomes in one query bounded by the requested targets.
Offline dispatch and convergence deadline failures append a failed guest request
outcome in the same transaction as the generic resource failure. They preserve
host diagnostics and create no guest-channel failure generation or item evidence.
Later resource recovery cannot change that failed request into a success, and
unrelated host failures do not rewrite an already completed guest request.

GET projects desired and observed values independently, with matched/drift/unknown/
stale/failed item states. Only `failedItem` marks a failed row; missing facts can be
unattempted. Guest-chosen diagnostics remain in the redacted record. Operator
errors use a small exact-message allowlist and a safe fallback, including in
ordinary VM status and operation outcomes. Host/guest disconnection makes retained
facts unavailable as current proof. The timestamp is report receipt, not a guest
measurement timestamp.

A `guest_config` operation requires both the enclosing host verdict and matching
current guest read-back. Clearing intent succeeds from host acknowledgement alone.
Stopped/paused desired VMs defer guest work and receive no new guest deadline.
A later boot can realize unchanged deferred intent; a newer configuration mutation
supersedes the earlier request. PUT's optional `retry: true` creates a new generation
only when the current generation failed, even when intent is unchanged. Ordinary
unchanged writes remain no-ops. No operation resubmits desired state when polling
is interrupted.

The request transport and CLI file read are bounded at 8 MiB, allowing escaped JSON
for the shared model's bounded content/path payload; semantic limits still come
from STR-90's shared validator.

## Recorded fleet commands (STR-85)

`strato vm run --selector 'project=<uuid>,environment=production,tag:role=web' -- <argv>`
resolves an intersection of filters. `ids=<uuid;uuid>` selects an explicit list.
Environment and tag filters require a project; unknown, empty, duplicate and
oversized selectors fail closed. Resolution is capped at 100 targets and filters
tags in PostgreSQL. Tags narrow a query and confer no permission.

`POST /api/vm-fleet-runs` saves an immutable command and target snapshot for ten
minutes, without starting anything. The CLI prints the snapshot and asks for
`yes` (automation can explicitly pass `--yes`); `/vms/run` displays it before a
separate confirmation. `POST /api/vm-fleet-runs/:id/confirm` requires the exact
resolved ID list and rechecks **`vm:runCommand` for each VM**, using the same
acceptance path as a single recorded command. It also rechecks VM read access,
running state, opt-in guest-agent enablement and agent support. Inaccessible,
denied and ineligible VMs become explicit skipped entries. No `vm:exec` grant
is substituted. A newly matching VM never joins an already prepared run.
Confirmation bodies must contain 1–100 IDs; empty or oversized lists return
HTTP 400 before comparison with the snapshot, including repeat confirmations.
Expired unconfirmed previews are deleted by maintenance in indexed batches of
at most 1,000. Cleanup skips locked previews and preserves all confirmed runs
and their collected command results.

The parent and accepted children commit atomically. Repeat confirmations return
the same children. A run belongs to its initiating user and exact API key (or
browser session credential class); another key cannot confirm or read it.
Per-child requested/completed audit events retain the existing guest command
contract. Environment overrides and working directories are not fleet options.

The maintenance loop drains a durable queue. A PostgreSQL parent row lock
serializes competing replicas and allows at most eight pending dispatched
children **per fleet**, not merely eight concurrent delivery calls. Each claim
commits before socket delivery. Lost responses, cancellations and crashes never
return a claimed child to the queue: its result or the recorded-command timeout
releases the slot. An unclaimed queue survives replica restart; its two-hour
budget bounds deferred dispatch. Definitive delivery failures are ordinary
child failures. Queued commands are authorized at confirmation, the acceptance
boundary, rather than carrying credentials into an asynchronous worker.

Client interruption after confirmation leaves accepted work running. Save the
printed run ID and use `strato vm run-results <id>` or load it at `/vms/run`.
Fleet polls expose per-VM status, exit code and at most 4 KiB from each stream;
individual operation reads retain the full bounded recorded output. Partial
failure completes the fleet normally; CLI waiting returns a failure exit status
when a VM is skipped, a child fails, or a command exits nonzero.

## Bounded workload log delivery (issue #1366)

When Loki is configured, VM and sandbox log ingestors each own a 4 MiB FIFO
with at most 4,096 entries. The budget includes all retained message strings,
agent identity, and a 128-byte per-entry allowance. Overflow evicts oldest;
an entry larger than the budget is rejected without evicting useful lines.
These are lossy workload logs: shedding never closes the authenticated agent
socket or affects exec/console sessions. Cached negative ownership answers are
rejected before enqueue. Cache misses are checked by one serial worker, with a
hard 1,024-pair cache bound and the existing 30-second TTL. Resource IDs over
256 UTF-8 bytes or agent keys over 1,024 bytes are rejected before retaining
cache keys; ordinary UUID IDs and authenticated identities fit these limits.

The worker flushes at 256 lines / 256 KiB or within 100 ms (size pressure is
checked every 5 ms), grouping complete Loki label sets in one HTTP request and
preserving each stream's arrival order. The active batch is separately bounded;
a single oversize line can occupy up to the FIFO budget. HTTP push has a
2-second deadline covering both response headers and body consumption, plus
a 64 KiB response-body cap. Transport/non-2xx failures
reach the ingestor, which sheds the failed batch and queued backlog and rejects
new lines for 30 seconds. The next arrival after cooldown permits one serial
probe; success resumes delivery. Failed telemetry is never retried. Outage
errors are rate limited across both ingestors. Shutdown discards pending logs
and cancels the active consumer without waiting on the backend.

Replica-local metrics use bounded kind/reason labels:
`strato_workload_log_queue_depth`, `strato_workload_log_queue_bytes`,
`strato_workload_log_dropped_total`, `strato_workload_log_push_failures_total`,
and `strato_workload_log_batch_duration_seconds`. Aggregate queue gauges by sum
across replicas. Drop reasons distinguish overflow, unowned, backend unavailable,
failed push, and shutdown. Payload estimates bound retained queue data rather
than claiming an exact allocator/RSS measurement. A non-cooperative injected
push closure can retain one active batch until it returns; production uses the
HTTP client's deadline and task cancellation.
