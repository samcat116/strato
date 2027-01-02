# Control Plane Code Architecture

The control plane is a Swift 6 / Vapor 4 application under `control-plane/`
(SwiftPM package `strato`). It owns the API, the database (the only durable
truth), the scheduler, authorization, and the agent connection. This page maps
the code for contributors. The system-level design is in
[overview](./overview.md), [multi-replica](./multi-replica.md),
[scheduler](./scheduler.md), and [wire-protocol](./wire-protocol.md).

## Targets and layout

Targets under `control-plane/Sources/`:

- **`App`** — the control plane, as a library. `ControlPlaneMain.swift`,
  `configure.swift` and `routes.swift` sit at the top level, then:

  | Directory | Contents |
  |---|---|
  | `Bootstrap/` | One file per startup phase (see [Boot sequence](#boot-sequence)) |
  | `Controllers/` | `RouteCollection` structs, one per resource area (`VMController`, `SandboxController`, ...); WebSocket endpoints are suffixed `WebSocketController` |
  | `Models/` | Fluent models plus `…DTOs.swift` bundles |
  | `Migrations/` | `CurrentSchemaBaseline` and the forward `AsyncMigration`s, verb-named (`Create…`, `Add…To…`, `Backfill…`, `Drop…`) |
  | `Services/` | Service actors and structs, with `SCIM/`, `SPIFFE/`, `SandboxPreviews/` and `Sweeps/` subdirectories |
  | `Workflows/` | Multi-step create paths: `VMCreationWorkflow`, `SandboxCreationWorkflow`, `SandboxForkWorkflow` |
  | `IAM/` | The authorization engine: `IAMAuthorizer`, the Cedar encoding (`Cedar/`), `IAMRoleRegistry`, `AccessPolicyWriter`, `WhoCanService`, decision recording — see [iam](./iam.md) |
  | `LiveMigration/` | The control-plane half of [moving a running VM](#moving-a-running-vm) |
  | `Middleware/` | The request pipeline: authentication, rate limiting, audit, idempotency, authorization |
  | `OpenAPI/` | Handlers generated from `Sources/App/openapi.yaml`. `ProjectsAPIService.swift` implements the project routes; the `filter` in `openapi-generator-config.yaml` selects which operations are generated |
  | `Commands/` | Operator commands (`BootstrapCommand`, `GrantPlatformAdminCommand`, `DNSExportCommand`, ...) |
  | `Extensions/` | `Request+…` per-object authorization helpers, `ListPaging.swift`, `Application+LazyService.swift` |
  | `Telemetry/` | Static metrics facade (`Telemetry.…`) and observability bootstrap |

- **`Run`** — the executable: only `@main`, which calls
  `ControlPlaneMain.run()`. Its product is named `App`, so the binary is
  `./App`. `App` is a library because `AppTestSupport` (a regular target)
  imports it, and SwiftPM does not expose an executable target's module to a
  non-test target.

- **`StratoAPITypes`** — the OpenAPI-generated request and response types,
  built from the same `openapi.yaml` (a symlink into `App/`).

- **`SPIREServerAPI`** — the hand-written SPIRE gRPC client and its generated
  protobuf, kept separate so generated code stays out of `App`. It reaches the
  SPIRE server either in plaintext (the local admin socket, or a loopback TCP
  bridge in front of it — the Compose topology) or over mTLS to the server's
  TCP endpoint, presenting the control plane's own SVID from the SPIFFE
  Workload API (`SPIFFE_ENDPOINT_SOCKET`; the Kubernetes topology, where the
  entry must carry `admin = true`).

Tests use Swift Testing and are split by domain across five targets —
`AppIdentityTests`, `AppIAMTests`, `AppResourceTests`, `AppNetworkTests`,
`AppPlatformTests` — over a shared `AppTestSupport` fixture library. The split
keeps incremental builds fast: a module's `-emit-module` job is single-threaded
and re-runs whenever any file in it changes. Keep the targets roughly balanced.

## Boot sequence

`configure.swift` runs the startup phases in order; each is an `Application`
extension in `Bootstrap/`. The ordering is load-bearing.

1. **Foundation** (`FoundationBootstrap`). Resolves every operator setting into
   `ControlPlaneConfiguration` (a malformed value stops startup), captures the
   per-process instance identity (`replicaID`), bootstraps OpenTelemetry, and
   installs the **background task registry** before anything can spawn work.
2. **HTTP pipeline** (`HTTPPipelineBootstrap`). Middleware, outermost to
   innermost:
   1. request-log metadata and, when `REQUEST_LOGGING` is on, one structured
      access-log line per request;
   2. `TracingMiddleware` (one server span per request) and
      `MetricsMiddleware` (RED metrics per route);
   3. `DatabaseTransientErrorMiddleware` and security headers;
   4. sessions;
   5. the bearer authenticator, then `User.sessionAuthenticator()` — in that
      order, so a bearer credential is never promoted into a browser session;
   6. `ServiceContextRestoringMiddleware`, which re-binds the trace context
      that the future-based session middleware severs;
   7. rate limiting, audit, cross-origin checks, credential restriction, and
      user security (SSF revocation enforcement);
   8. `DeviceSessionMiddleware` offers device binding after HTTPS sign-in.
      Browsers that enroll need a short-lived companion cookie. Renewal
      requires proof of the device key and passes the same revocation checks
      as other browser requests.
   9. `IdempotencyMiddleware` (see [idempotency](./idempotency.md));
   10. `AuthorizationMiddleware`, the structurally default-deny gate. It runs
      in every environment, including tests.
3. **State stores** (`StateStoresBootstrap`, called from the pipeline phase
   because sessions are middleware). Two Valkey-backed stores are configured
   separately because their failure contracts are opposites:
   - `ValkeyCoordinationStore` fails open. Losing it degrades convergence
     latency, not correctness. It reads `VALKEY_*`.
   - Session storage cannot fail open: losing it logs every user out. It reads
     `SESSION_VALKEY_*` and falls back to the coordination endpoint when those
     are unset, sharing one client.

   Startup fails if either endpoint is missing or unreachable. Session keys
   carry an idle TTL (`SESSION_TTL_SECONDS`, default 7 days) that every read
   slides; the driver skips the write-back when a request left the session
   unchanged. The session record holds the device binding and outstanding
   challenge. Valkey compares the original record before saving changes so
   only one replica can accept a given proof. Under `.testing` the stores are
   `InMemoryCoordinationStore` and
   Fluent sessions. This phase also configures secrets encryption.
4. **Database** (`DatabaseBootstrap`). Waits for Postgres, registers the
   migrations and applies them with `SchemaMigrator`. There is no separate
   migrate step, so every replica of a rolling upgrade enters this phase at
   once; [Model and migration conventions](#model-and-migration-conventions)
   explains how that is made safe. `STRATO_RUN_MIGRATIONS=false` turns a
   replica into a verifier that refuses to boot if anything is unapplied.
5. **Startup reconciliation** (`StartupReconciliation`). Gives
   role bindings without a policy one (`PolicyLinker`), compiles the Cedar policy set at its current version, and
   encrypts stored secrets. Grant completeness is a schema-migration
   invariant; startup does not scan membership relations to repair
   `role_bindings`.
6. **Runtime modules** (`RuntimeBootstrap`). Registers the scheduler
   (`app.useScheduler`), SPIRE validation and registration, guest identity
   issuance, the key service, JWT-SVID authentication, and sandbox previews.
7. **Lifecycle** (`LifecycleBootstrap`). Registers the background loops —
   agent maintenance, guest-exec session maintenance, workload log ingestion,
   audit retention, the IAM decision log, SSF polling, webhook delivery — the
   drain-signal handler, and the operator commands.
8. The readiness gate opens, `routes(app)` registers the routes, and
   `assertAllRoutesClassified()` refuses to start if any route lacks an
   authorization classification.

Services are exposed through lazy accessors
(`Extensions/Application+LazyService.swift`): `app.scheduler`,
`app.coordination`, `app.agentService`, and so on.

## Key services

The ones to know when navigating `Services/`:

- **`AgentService`** (actor) — owns agent connections: registration,
  heartbeats, and the sync and report entry points. It is split across
  `AgentService+Registration`, `+DesiredState` and `+ObservedState`.
  `WebSocketManager` tracks which sockets this replica holds.
- **`AgentMaintenanceLoop`** — the periodic tick that runs stale-agent
  detection and the sweeps. See [Background work](#background-work).
- **`DesiredStateAssembler`** (`app.desiredStateAssembler`) — assembles the
  full authoritative `DesiredStateMessage` for one agent straight from
  Postgres: VM and sandbox specs, network scope, security groups, floating
  IPs, registry material, agent-update payload, per-VM instance metadata. It
  only assembles; when to sync stays with `AgentService`.
- **`ObservedStateApplier`** (`app.observedStateApplier`) — folds an agent's
  `ObservedStateReport` into the database: observed status and generation,
  convergence transitions, deletion-by-absence, guest info, reservation
  release, and the teardown verdicts described below. Decoding, the ownership
  check, the agent-row refresh and per-agent ordering stay with
  `AgentService`. Entries that only repeat what is settled are left out; see
  [Reports that repeat themselves](#reports-that-repeat-themselves).
- **`ResourceMutation`** — accepts one asynchronous lifecycle mutation on a
  VM, sandbox or volume. A controller names a transition and a dispatch
  strategy; `ResourceMutation` applies the desired-state change, stamps the
  convergence deadline, appends the attribution event and hands off to the
  agent, all in one transaction. It reaches agents through the
  `AgentDispatch` seam (`agentIsOnline`, `syncDesiredState`), which
  `AgentService` implements and tests replace with a fake.
- **`CoordinationService`** (actor) — the Valkey layer: agent presence keys,
  singleton sweep locks, placement reservations, and the fleet-wide
  desired-state doorbell. See [multi-replica](./multi-replica.md).
- **`ReplicaMessageBridge`** (actor, `app.replicaBridge`) — the cross-replica
  seam over `CoordinationService`: the broadcast doorbell and the subscription
  lifecycle. It delegates acting on a doorbell back to `AgentService` through
  `ReplicaBridgeDelegate`.
- **`SchedulerService`** (actor) — placement decisions; see
  [scheduler](./scheduler.md).
- **`IPAMService`** — IPv4/IPv6 allocation from a `LogicalNetwork`'s subnets,
  plus floating IPv4 addresses from `FloatingIPPool` ranges.
- **`QuotaEnforcementService`** — reserves and releases quota against project,
  folder and organization.
- **`VMSpecBuilder` / `SandboxSpecBuilder`** — assemble the hypervisor-neutral
  specs sent to agents.
- **`VolumeService`**, **`ImageFetchService` / `ImageValidationService`**,
  **`ImageObjectStore`** (where image bytes live — filesystem or
  S3-compatible, selected by `IMAGE_STORAGE_BACKEND`; see
  [storage](./storage.md)), and **`RegistryClientService`** (OCI tag
  resolution and pull tokens for sandboxes).
- **`DNSZoneService` / `DNSZoneAssembler`** — zone CRUD and network
  attachment, plus on-demand assembly of a zone's contents; see
  [dns](./dns.md).
- **`ConsoleSessionManager` / `GuestExecSessionManager`** — bridge browser
  WebSockets to the agent socket for consoles and guest exec. See
  [Interactive sessions](#interactive-sessions).
- Identity and compliance: `WebAuthnService`, `OIDCIdentityService`,
  `AuditService`, `SSFService`, the `SCIM/` handlers, and the `SPIFFE/`
  services (SPIRE identity validation and registration).
- Hierarchy and reporting: `OrganizationAccessService` (the organization
  filter used by list endpoints), `HierarchyTreeBuilder`,
  `QuotaUsageService` / `QuotaComplianceService`, `ProjectStatsService`.
- **`HierarchyMaintenanceService`** — backs the system-admin-only
  `GET /api/hierarchy/validate` and `POST /api/hierarchy/repair`. The tree is
  stored twice: as relational parent links and as the materialized `path` and
  `depth` on each folder and project. The links are the source of truth
  (authorization walks them). Validation re-derives every path from them and
  reports rows that disagree, parent cycles and missing parents;
  `repairOptions.rebuildPaths` rewrites what it found.

### Interactive sessions

`ConsoleSessionManager` carries both of a VM's consoles:

- The **serial console** upgrades in one step (`GET /api/vms/:id/console`). It
  has one owner per VM: a new session supersedes the previous one, whose
  browser gets a final `error:` line saying the console moved.
- The **graphics console** is minted and attached in two steps.
  `POST /api/vms/:id/console/vnc` returns a single-use session and
  `GET …/console/vnc/:sessionID/attach` upgrades it. The split lets each
  failure return a status code instead of a disconnect after the upgrade: 409
  when the VM was created headless, 503 when its agent socket is held by
  another replica. Graphics viewers are not superseded, because QEMU
  multiplexes RFB clients.

Exec sessions reach an agent socket on another replica through
`AgentSessionRelay`; see
[multi-replica](./multi-replica.md#live-sessions-across-replicas).

Both directions of both consoles run through a serial pump, because a
task-per-frame relay can transpose frames. Output toward the browser is
bounded:

| Limit | Value |
|---|---|
| Per session, handed to the WebSocket and not yet written | 4 MiB or 1,024 frames |
| All interactive sessions on a replica | 256 MiB and 1,024 sessions |
| Grace for the close handshake after a server-initiated close | 10 seconds |

A browser that stops reading, or whose socket fails, ends its session: the
agent stream is closed and the session unregistered. Bytes are never dropped
from a live stream.

## Request lifecycle: `POST /api/vms`

The canonical mutation path (`Controllers/VMController.swift`,
`Workflows/VMCreationWorkflow.swift`):

1. **Middleware** authenticates (session, API key or OAuth token) and
   `AuthorizationMiddleware` evaluates the check derived from the method and
   path through the Cedar evaluator. Every route is classified public,
   login-only, resource-mapped or handler-checked. Public paths such as
   `/health`, `/auth/*`, `/agent/ws` and image downloads (authenticated
   in-handler by agent SVID or user session) are allowlisted. System admins
   are allowed by a built-in policy inside the evaluator, not by a bypass.
2. The handler validates the request: the image must be `.ready` and readable,
   the user needs create rights on the project (`req.can` / `req.authorize`;
   organization membership alone is not enough), and the environment and
   network selections are checked.
3. **One transaction**, retried on constraint failure for IPAM races: quota
   reservation → VM row → `setDesiredStatus(.shutdown)` (bumps `generation`) →
   the convergence deadline → NIC rows with IPAM-allocated addresses → a
   `ResourceEvent` row. The desired-state change and the event commit
   atomically. No role is granted: the creator reaches the VM through their
   role on the project.
4. The handler returns **202 Accepted** with
   `{resource, targetGeneration, mutationId}`. The client refetches the VM
   until its `conditions` say it converged.
5. The rest runs off-request on `app.backgroundTasks`: scheduling, placement,
   and a desired-state sync to the chosen agent.

### Lifecycle verbs

Start, stop, pause, resume and delete follow the same shape through
`ResourceMutation.accept(...)`, which then drives a dispatch strategy in the
background. For the state-sync strategy that is
`AgentDispatch.syncDesiredState(agentId:includingNetworkController:)`: ring the
local and broadcast desired-state doorbells so whichever replica holds the
agent's parked poll wakes it. Only a create, delete, attach or detach also wakes
the site's network controller. A lost doorbell is harmless: the agent refetches the full state
unconditionally on its own interval. Poll timing is described in
[multi-replica](./multi-replica.md).

- **No double-submit `409`.** Desired state is level-triggered, so two
  overlapping writes leave the last one standing and the agent converges on
  it.
- **Delete is the exception.** Once a delete is accepted, every other mutation
  of that resource answers `409` and only another `DELETE` is accepted.
  `accept` checks this under the row lock. Accepting a VM's delete also marks
  its boot volume for removal.
- **Overlap is serialized.** A handler loads its resource before the
  transaction opens and later saves the whole row, so `accept` first locks the
  row and re-reads the columns the reconciliation loop owns
  (`ConvergingResource.adoptReconciliationState`). Otherwise a stale snapshot
  would move `observedGeneration` backwards, null a `hypervisorId` the
  scheduler had just assigned, or drop a racing mutation's generation bump.
  Guest telemetry (guest-agent view, balloon stats, exit code) is left out of
  the refresh because every agent report rewrites it.

### Resizing: `PUT /api/vms/:id`

A sizing change follows the same flow.

- **Running VM.** vCPU growth and memory changes are validated against the
  `maxCpu` / `maxMemory` ceilings the VM was started with (`422` naming the
  restart otherwise), reserved against quota as a delta, written with a
  generation bump, and answered `202`. Desired status is unchanged: a resize
  is a spec change.
- **vCPU shrink on a running VM** is a `422` before quota or generation moves.
  Live vCPU unplug is not supported; stop the VM, resize it, and start it
  again. A smaller target can still supersede a pending growth request. If the
  live runtime races ahead of its report, the agent refuses the shrink rather
  than advancing convergence.
- **Stopped VM.** The new sizing and ceilings are persisted and answered
  `200`, and the new generation is sent to the placed agent. For a QEMU vCPU
  shrink the agent updates the persistent libvirt definition before it
  acknowledges that generation or starts the VM.
- **Quota** follows the current sizing, never the ceiling, and the resize path
  recomputes its delta against the committed sizing under the row lock. The
  scheduler's placement figures are the same current values.

The same endpoint carries `balloonTarget`, the memory an operator holds the
guest to. It moves no quota: the grant stays committed and the guest takes the
memory back when the target is cleared. Omitting the field leaves the current
target alone; an explicit `null` clears it. The target must be at most
`memory` and at least 128 MiB.

## Convergence

**Mutations settle from observed state, not from the HTTP request.** The
answer lives on the resource as a `conditions` block
(`Models/ResourceConditions.swift`): `converged`, `targetGeneration`,
`observedGeneration`, `phase`, `degraded`. Nothing stores it:

```
converged = observedGeneration >= generation
          ∧ desiredStatus.isSatisfied(by: status)
          ∧ failedGeneration ≠ generation
```

`phase` and `degraded` read the `convergence_phase`, `last_error` and
`failed_generation` columns that `ObservedStateApplier` mirrors from each
report and clears when an attempt succeeds. VM and Sandbox also persist
`last_error_at`, stamped only when the error/generation pair changes and
exposed as `degraded.lastErrorAt`.

A client refetches the resource. It is done when `converged` is true at or
past its `targetGeneration`, and failed when `degraded.sinceGeneration` equals
it. The third clause makes those two answers mutually exclusive.

One protocol extension, `ConvergenceDerived`, supplies both
`conditions.converged` (what clients poll) and `isConverged` (what the
webhook edge and the stuck sweep read), so they cannot disagree. The
deliberate exception is `Volume.bytesAtRest`, which `canSnapshot` /
`canClone` read: those verbs need "nothing is mid-write", not "the last change
landed".

### Success and failure

Both outcomes commit in one transaction (`ResourceConvergence.recordSuccess` /
`recordFailure`). The write that closes a transition — `convergence_deadline`
going nil, or `failed_generation` reaching `generation` — is also what stops
it being detected again, so it commits together with the
`operation.completed` / `operation.failed` outbox row and, on failure, the
`failed` resource event. `ObservedStateApplier` defers its own row save into
those calls for the same reason.

A failure is visible on the resource only briefly. `recordFailure` abandons
what the mutation asked for at a new generation and syncs the agent, so within
about a second `degraded` is gone and the resource reads as converged past the
failed target. The `failed` resource event is what lasts; a client that wants
one mutation's verdict asks `GET /api/operations/{mutationId}`.

The verdict path is gated by `convergence_deadline`:

- **With a deadline**, a current-generation failure realigns the unachieved
  desired state and emits `operation.failed`.
- **Without one**, it is a steady-state repair failure. The applier persists
  the observed status, error and timestamp, leaves desired status and
  generation unchanged, and emits no mutation outcome, so the agent can
  recover at the same generation.

### Sweeps that back convergence

**The stuck-convergence sweep.** Every accepted mutation stamps
`convergence_deadline = max(existing, now + budget(kind))`, so a reboot issued
during a slow create cannot shorten the create's runway. Budgets come from
`OperationResourceKind.completionBudgetSeconds(for:)`. Past the deadline the
resource is marked `degraded`, its unachieved intent is realigned with
observed reality, and the agent is synced if that made a new generation. The
sweep runs lock-free on every replica: the write is idempotent, and clearing
the deadline is a conditional `UPDATE` that exactly one pass wins, so the
completion webhook fires once.

**The steady-state divergence sweep.** Each tick counts VMs and sandboxes with
no deadline, a non-absent desired state, an acknowledged generation, and an
unsatisfied observed status lasting at least 15 minutes. It records
`strato_diverged_workloads{kind="vm|sandbox"}`, zeros included. A nullable
`divergence_detected_at` marker is claimed with a conditional `UPDATE`, so
every replica may sweep while only one logs the warning for an episode.
Convergence or a new observed-status episode clears the marker. The sweep
emits no webhook and bumps no generation.

### Volumes and snapshots

`Volume` is a `ConvergingResource` and a `FinalizableResource` like `VM` and
`Sandbox`, with the same generation pair, `conditions` block,
`convergence_deadline` and finalizer list. Create, delete, attach, detach,
resize and clone all answer `202`.

- `VolumeStatus` is purely observed. The control plane never writes
  `attaching`, `detaching`, `resizing` or `cloning`; `ObservedStateApplier`
  derives the status from what the agent reports.
- `resolveForStuckOperation` reverts a failed attachment but not a failed
  size. An unachieved attach left in place would replay destructively on
  every sync; a desired size larger than reality is harmless to re-attempt.

The three snapshot families — `VolumeSnapshot`, `VMSnapshot`,
`SandboxSnapshot` — are also `ConvergingResource`s and
`FinalizableResource`s. Capture, delete and export answer `202`. They are
three tables because they have three quota paths, three IAM node types, and
completion budgets that differ by an order of magnitude. Their shared shape
is `SnapshotArtifactResource`, so the assembler, the applier, the retention
sweep and the finalizer reap are each written once.
`SnapshotArtifactMutation` is the accept side; `SnapshotRetentionSweep`
handles expiry — see [storage](./storage.md#retention).

### Reboot and restore

A VM reboot and a VM or sandbox restore are edges, not states: a reboot starts
and ends `running`. `VM.requestReboot` and `requestRestore` therefore bump a
monotonic nonce beside the ordinary generation. The agent applies each nonce
once against a record in its own durable manifest, and the generation bump
carries the mutation through conditions, the stuck-convergence sweep and the
webhook like any other.

These endpoints refuse with `409` when the VM is unplaced, its agent is
unknown, or a required backend capability is not advertised, because such a
request would otherwise be reported converged when nothing happened.

### The operations API

`GET /api/operations/:id` (`Services/OperationFacade.swift`) is read-only. It
resolves the `resource_events` row a mutation wrote and synthesizes a status
from the outcome recorded for it, or else from the resource's conditions.

**Delete** is the one mutation the resource cannot answer for. Its success is
the resource ceasing to exist, and a `404` means deleted, never-existed and
not-authorized alike. So the reap appends a terminal `resource_events` row
inside its claim transaction, and the façade answers deletes from that
record. A delete's verdict is judged only by that evidence: a delete past its
deadline reads `pending`, not `failed`, because a slow teardown is not a
failed one. The deadline still degrades the resource, where an operator can
see why it is slow.

**Failures** are recorded too. `recordFailure` appends a `failed` event with
the reason, in the transaction that abandons the intent, for every request it
settles: the one that asked for the failed generation and any older one the
agent never confirmed. It does so only while a convergence deadline is live,
so a later fault cannot rewrite an operation that already finished. The
façade reads a recorded outcome before the conditions, and a recorded failure
is final.

### Resource events

Every mutation appends a `resource_events` row in its own transaction: the
acting principal (type and id), the resource kind, id and name, the mutation
kind, the target generation, and the organization and project. Rows are never
updated and never swept; a `BEFORE UPDATE OR DELETE` trigger enforces that. A
`phase` column separates the request from its outcome:

| `phase` | Written by |
|---|---|
| `requested` | The mutation |
| `completed` | The finalizer reap, for a delete |
| `failed` (with `failure_reason`) | `recordFailure` |

`ResourceMutation.accept` covers every mutation except VM and sandbox create,
whose retrying transactions append their own events.

### Finalizers

`DELETE` never removes a row; finalizers do. A delete marks desired state
`.absent` and stamps the resource's `finalizers` list with the cleanup
participants its teardown owes: `agent.absent` for a placed workload,
`boot-volume.absent` for a VM with a boot volume. A VM whose agent is offline,
or that has none, gets `vm.offline-reap` instead of `agent.absent`. Each participant clears its own token,
and `ResourceFinalizerService.clear` reaps the row when the last token goes —
external cleanup, IAM bindings, the record, quota, and the placement
reservation (`FinalizableResource.reap`).

- A token is cleared with a single `array_remove`, never a read-modify-write,
  so two participants on two replicas cannot lose each other's update.
- The reap claims the row (`SELECT … FOR UPDATE`) in its own transaction, so
  exactly one of two racing clears reports the removal.
- Clearing the token and reaping the row are two commits. A crash in between
  leaves a terminating row with an empty list, which the next trigger reaps.
- `agent.absent` re-triggers on every observed-state report. The direct path
  and unattended expiry deletions have no such trigger, so
  `sweepOrphanedTerminatingResources` (cluster-singleton, 60-second budget) is
  the universal backstop. It retries `vm.offline-reap` at any age.

The observed-state applier clears `agent.absent` once a report confirms absence,
and the boot volume's reap clears `boot-volume.absent`. Offline or unplaced
workloads take the direct path, so a dead agent cannot make them undeletable. It
clears a VM's `vm.offline-reap`, and `agent.absent` for other resources. That
path reports whether the row is actually gone; when another participant still
holds it, nothing terminal is recorded.

IP address release, DNS deregistration and floating-IP release are database
cascades (`vm_interface_addresses` CASCADE, zone contents derived on demand,
`floating_ips.interface_id` SET NULL), not finalizer tokens. They become
participants only if they gain an effect outside the row's transaction.

## List paging

Every resource list (VMs, sandboxes, volumes, networks, security groups,
floating IPs and pools, agents, enrollments, sites, users, images, snapshots,
quotas) returns a `PagedResponse` envelope — `items` plus `total`, `limit` and
`offset`. `limit` defaults to 50 and is capped at 500
(`Extensions/ListPaging.swift`).

Handlers keep a deterministic sort (`createdAt` or `name`, `id` tiebreak) and
authorize before slicing, so `total` counts exactly the rows the caller may
read. VM and sandbox lists authorize lightweight candidate IDs, then load
NICs, addresses, enforcement and identities only for the selected page.
Volume lists authorize the candidate projects, then count and page in SQL
before loading replicas. The other list families slice their authorized row
sets in memory.

## The agent connection

`Controllers/AgentWebSocketController.swift`,
`Controllers/AgentDesiredStateController.swift` and
`Services/AgentService*.swift`:

- **Two channels.** The agent holds a WebSocket at `/agent/ws` for
  registration, heartbeats, observed-state reports and console, exec and log
  frames, and fetches desired state by long-poll from
  `GET /agent/desired-state`. See [wire-protocol](./wire-protocol.md) for the
  message catalog.
- **Frame limits.** 16 MiB maximum WebSocket frame. Frames that arrive before
  authentication completes are buffered, up to 4 MiB, and replayed once the
  agent is identified.
- **Hybrid post-quantum key exchange.** The Envoy listener terminating the
  agent connection prefers `X25519MLKEM768` (ML-KEM-768 + X25519), which
  protects recorded handshakes against later decryption. Agents offer the
  group by default; it requires Envoy >= v1.39.0, and the curve list is
  configurable through `spire.envoy.tlsParams.ecdhCurves` in the Helm chart.
- **One authentication path: SPIFFE mTLS.** The XFCC header is trusted only
  from the pod-local Envoy sidecar and the certificate is re-verified against
  the SPIRE trust bundle. The SVID's SPIFFE ID names the agent, and the
  `?name=` query parameter must match it. Site and organization scope come
  from the node's enrollment row, so an unattested agent cannot connect.
- **Agents are keyed by full SPIFFE ID, never by bare name.** The connection
  map, the Valkey presence key and console and exec session ownership all use
  `spiffe://<trust-domain>/agent/<name>` (`AgentIdentity.key`), and `agents`
  and `agent_enrollments` are unique on `(trust_domain, name)`. Logs and
  metric labels show bare names.
- **Sync assembly** (`DesiredStateAssembler.assemble`) reads the authoritative
  set from Postgres — VMs with volumes, NICs and image artifacts (download
  URLs are mTLS-authenticated relative paths, so nothing expires), sandboxes
  with pull credentials, and the logical networks in the agent's scope — into
  one `DesiredStateMessage`. Each VM also carries the `InstanceMetadata` its
  link-local metadata service serves, built from rows the assembly already
  loaded. Assembly runs for every agent on every sync, so it must not add a
  per-VM query.
- **Observed-state ingestion** chains per-agent tasks so reports apply in send
  order. `ObservedStateApplier.apply` updates observed status and generation,
  settles convergence with its webhook in the same transaction, and confirms
  deletions by absence from the report.
- **Deleting a container of workloads refuses rather than cascading.**
  `vms.project_id` is `ON DELETE RESTRICT`. `DELETE /api/projects/:id` and
  `DELETE /api/organizations/:id` both pre-check and map the database's
  refusal to a 409 naming the projects that block it.

### Authorizing a teardown

An agent that holds a workload no sync listed reports it rather than
destroying it. The applier decides once and records the verdict in
`agent_workload_claims`:

| Control-plane record | Verdict |
|---|---|
| None | `tombstoned`, at a generation above whatever the agent last applied. `DesiredStateAssembler` returns these rows as the sync's `tombstones`, so an authorized teardown is the only kind there is. |
| On this agent | `held`. The sync is the bug. Teardown is refused permanently, logged at `error`, and counted (`strato_workload_teardowns_withheld_total`). |
| On another agent | `held`, tagged with that agent's id. This is the re-enrolled-node case. `POST /api/agents/:id/actions/adopt-workloads` re-points only workloads the target agent reports holding and the source still owns. |

Claims retire when the agent stops reporting the workload, or when its record
comes back before the teardown converges.

## Trust domain

The control plane, agents and guests live in one SPIFFE trust domain
(`SPIRE_TRUST_DOMAIN`, default `strato.local`). `SPIREService` holds that
domain's roots and refuses a certificate that names any other. Agents and
enrollments record their trust domain, and `(trust_domain, name)` is an
agent's identity. If the configured domain changes, rows from the old one
cannot be enrolled or renewed, and their SPIRE entries can only be revoked
with `?skipSpireDeprovision=true` after removing them out of band.

**Guest certificates use a trust domain per organization**,
`org-<16 hex digits>.<platform trust domain>`, with its own authority whose
key lives in the [key service](../deployment/key-service.md).
`org_trust_domains` has a row for each organization that has turned a
certificate on, with the domain's public roots. Deleting the organization
marks the row `deleting`, which stops issuance for good. See
[guest identity](./guest-identity.md#certificates).

## Reports that repeat themselves

Every agent reports its complete inventory about every 20 seconds, and nearly
all of it says the same as before. Applying an entry costs a transaction with a
row lock and several reads, so each replica remembers which entries changed
nothing (`SettledObservations`) and leaves them out of the next report.

An entry for a VM, volume or snapshot counts as settled only if the apply left
the resource converged, with no error, phase or deadline. It is kept with a
digest of the observation and the row versions (PostgreSQL's `xmin`) of
everything the observation was judged by. At the start of each report one
statement reads the current versions of all rows placed on that agent. If the
digest and all versions are the same, the entry is skipped: applying it would
have changed nothing when the versions were read.

- **The memory is never the truth.** Any write to a row gives it another `xmin`
  and sends its entry through the ordinary path again, whoever wrote it. Another
  replica or a restarted one starts without entries, which costs one or two
  ordinary reports.
- **A report that leaves something out is applied in full for it.** Absence,
  errors and steps in progress are judged each time.
- **Something new that an observation is judged by belongs in the versions.** If
  the apply of a VM, volume or snapshot starts to read another row, add that row
  to `InventoryVersions.read`, or a change of it stays unnoticed while the host
  repeats its report.
- **Telemetry doesn't count as a change.** Resource telemetry, balloon
  statistics and the guest agent and identity checks of settled VMs are written
  with one statement for up to 200 VMs. It skips rows that changed or that
  someone has locked, and the next report applies those in full. These writes
  leave `updated_at` alone.
- **Sandboxes, and VMs with a guest configuration, always take the ordinary
  path.** Their reports carry evidence that is recorded each time.

## Reports that have to wait

Reports of one agent are applied one after the other, in the order they came
in. If a replica or PostgreSQL falls behind, agents go on reporting, so what
waits needs a limit (`WaitingReports`):

- A new report takes the place of the last one that still waits, because it is
  the complete newer picture. So a busy replica has less to do, and the lag
  doesn't grow with every report.
- A report is only replaced by one of the same session that says everything it
  says. A failure, the exit of a sandbox, a confirmed deletion, an
  acknowledgement, a step of a migration, or anything listed there that the
  newer one doesn't list keeps the older one waiting. So does a status or an
  optional fact that the newer one couldn't read. The same goes for a report
  that something else waits behind, such as the start of a new session.
- If a report can't replace another and the agent already has 16 reports or
  32 MiB waiting, or the replica 256 MiB, the control plane closes that agent's
  connection. An agent starts its next session with a complete report, and
  repeats a failure for as long as it lasts. As with any broken connection, a
  failure that was overcome before then shows up as the success it became.

Bytes are counted as they came over the wire, and take several times as much
memory. Heartbeats, consoles and guest commands don't wait behind reports. Metrics:
`strato_observed_reports_waiting` and the others in
[observability](../deployment/observability.md#agent-lifecycle-vm-health). If a
report gets a new field whose loss would matter, add it to
`ObservedStateReport.saysEverything(in:)`.

## Background work

`AgentMaintenanceLoop` runs two loops on every replica, each with a pass every
30 seconds (injectable for tests), counted from the start of the last pass. One
watches the agents: stale-agent detection (60-second heartbeat threshold) and
fleet metrics. It never waits for the other, so a slow sweep doesn't keep a
silent agent online.

Silent agents are looked up and marked 50 at a time. If Valkey doesn't answer,
the pass stops asking and goes by the heartbeats in PostgreSQL. The write checks
each heartbeat again against the database clock, so an agent that was heard in
the meantime stays online. It skips rows that are locked, leaving them to the
next pass, and only the replica whose write hit reports the loss.

The other loop reads one instant from PostgreSQL per pass, so a replica's wall
clock cannot expire data early, then runs:

- pub/sub subscription re-arming;
- the sweeps: stuck convergence, steady-state divergence, stranded volume
  attachments, Ceph image bases, live-migration deadlines, hosts that are
  being emptied, orphaned
  terminating resources, idle and expired sandboxes, snapshot retention,
  volume snapshot exports, image object cleanup and abandoned image imports,
  and agent auto-update rollout;
- every 120 ticks, pruning of expired idempotency keys and organization
  invitations.

Locking differs by sweep:

- **Singleton sweeps** take a lock with
  `app.coordination.acquireSweepLock(...)` (Valkey `SET NX EX`, 25-second TTL,
  released by expiry). Locking fails open: the sweeps are idempotent, so a
  duplicate pass beats no pass.
- **Stuck convergence** takes no lock. Its verdict is computed from the row
  and written idempotently, and its one non-idempotent effect, the completion
  webhook, is claimed by a conditional `UPDATE` on the convergence deadline.
- **Live migration** takes no sweep lock: it changes a migration only under
  that row's lock, so a second replica finds nothing left to do.
- **Emptying hosts** takes no sweep lock: a VM can only be in one active
  migration, a replica that finds one adopts it, and the limit of moves at a time
  is checked in the transaction that starts one, under the host's drain lock.
- **Steady-state divergence** takes no lock. Its count is harmless to repeat
  and its warning is claimed through `divergence_detected_at`.
- **Image object cleanup and import recovery** take no lock: they claim rows
  atomically against PostgreSQL's `now()`.

Fire-and-forget work must go through `app.backgroundTasks.spawn { ... }`
(`Services/BackgroundTaskRegistry.swift`). Shutdown drains the registry so
in-flight database writes finish before Fluent tears down its pools, which is
also what makes the test harness safe.

## Moving a running VM

`LiveMigration/` holds the control plane's half of live migration.
`POST /api/vms/:id/migrate` checks the VM, lets the scheduler choose among the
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

### Emptying a host

`AgentDrainService` moves every VM it can off one agent. `agents.cordoned` keeps
new work away: the scheduler leaves the agent out, and each placement checks
again under the agent's placement lock, which is also held to change the
column. So a placement either commits before the host is closed, and is part of
the drain, or chooses another host.

`agents.drain_status` is `running`, `stopped` or `finished`, and
`agent_drain_items` has a row for each VM that ran there at the start:

| Item | Meaning |
| --- | --- |
| `waiting` | To be moved, or to be tried again at `next_try_at` |
| `moving` | `migration_id` is under way |
| `moved` | It runs somewhere else |
| `stays` | It can't move, its move failed three times or was cancelled, or no host took it for ten minutes |

`advance` follows the moves, starts new ones up to two at a time, and finishes
the drain when no item is `waiting` or `moving`. It runs when a drain starts,
when one of its moves ends, and in the maintenance loop. The API doesn't show
the items but what each workload does now, so it also covers one that somebody
stopped or moved by hand.

## Model and migration conventions

- Fluent models: `final class X: Model, @unchecked Sendable`, snake_case
  columns, UUID IDs.
- VM and Sandbox carry the reconciliation quartet — observed `status`,
  `desiredStatus`, `generation`, `observedGeneration` — with helpers
  `setDesiredStatus` (bumps generation), `isConverged`, and
  `revertDesiredToObserved()` (called when a mutation fails so unachieved
  intent does not replay). They also mirror the agent's reported convergence
  progress: `convergencePhase`, `lastError`, `failedGeneration` and
  `lastErrorAt`. `convergenceDeadline` distinguishes an outstanding mutation
  from steady-state repair, and `divergenceDetectedAt` claims
  sustained-divergence warning episodes.
- `ResourceEvent` has no foreign key on any id it carries, because the audit
  row must outlive both the resource it names and the principal that acted.
- Migrations target Postgres (raw-SQL backfills gated on `as? SQLDatabase`).
  Never query live models in a migration; snapshot the columns in a private
  model instead. Registration order in `Bootstrap/DatabaseBootstrap.swift`
  matters when models select newly added columns.

### Startup wait

Startup waits for Postgres (`Bootstrap/DatabaseStartupWait.swift`) for up to
`STRATO_DATABASE_STARTUP_TIMEOUT_SECONDS` (default 30) before the migration
phase, because Docker ignores `depends_on` after a reboot. Only failures that
waiting can fix are retried: a wrong password or a missing database stops
startup at once. This wait and the migration lock timeout share the Helm
chart's startup-probe budget.

### `SchemaMigrator`

The migration phase is `SchemaMigrator` (`SchemaMigrator.swift`), not
`app.autoMigrate()`. Fluent's migrator takes no lock and wraps no transaction
around a migration and the `_fluent_migrations` row that records it. With
several replicas, concurrent boots would race the same migration, and a crash
between the DDL and the log row would leave a state no later boot can get
past. `SchemaMigrator` runs the whole phase on one pinned connection
(`db.withConnection`) and adds two properties:

- **A session-scoped advisory lock** in the typed `schema_migration`
  namespace, taken by polling PostgreSQL's non-blocking lock form against a
  deadline (`STRATO_MIGRATION_LOCK_TIMEOUT_SECONDS`, default 240), so a wedged
  migration on another replica is named rather than waited on forever. The
  default stays inside the Helm chart's five-minute startup-probe budget; keep
  the two coupled when overriding either. The lock is session-scoped because
  the phase spans many transactions. `AdvisoryLock` owns the two-`int4`
  keyspace, bounded wait, checked release and metrics. A losing replica waits,
  then finds nothing unapplied.
- **Each migration's `prepare` and its `MigrationLog` row commit together.**
  `connection.transaction { … }` is a silent no-op on a pinned connection —
  fluent-postgres-driver's `withConnection` returns a database flagged
  `inTransaction: true` without issuing a `BEGIN` — so the transaction is
  opened through `TransactionControlDatabase`. Pinning also keeps the
  connection budget at one; Vapor's Postgres pool defaults to one connection
  per event loop.

`UntransactedMigration` is the opt-out for the one statement Postgres forbids
in a transaction block, `CREATE INDEX CONCURRENTLY`. No production migration
conforms. A migration that opts out must be re-runnable (`IF NOT EXISTS`, no
read-then-write over live rows).

### Applied-catalog compatibility

A binary supports exactly the migration names registered by
`Application.registerMigrations()` in `Bootstrap/DatabaseBootstrap.swift`: the
frozen `CurrentSchemaBaseline`, its forward migrations, and explicitly
reviewed retired data-only records. `App.BackfillNetworkQuotaAccounting` is
the only retired record; it is recognized as applied but never run.

Both startup paths compare every `_fluent_migrations` name against that
history before applying pending migrations or opening readiness.

- An unknown applied name is an unsupported catalog, even if its change looks
  additive. Diagnostics name the entries and direct operators to a build that
  supports them. Batch numbers and name ordering are not schema versions.
- Known but unapplied migrations are a separate error when
  `STRATO_RUN_MIGRATIONS=false`.
- A fresh database boots with migrations enabled. A catalog with only
  supported entries advances through pending migrations.
- A database whose history predates `CurrentSchemaBaseline` cannot be upgraded
  in place.
- Rollback to a binary that lacks an applied migration is refused. Restore a
  compatible backup with its matching build, or run a build that supports the
  applied history. Do not delete migration log rows: that neither reverts
  schema changes nor establishes compatibility.

This checks recorded migration history, not arbitrary schema drift, and does
not establish that different binary versions can serve concurrently.

## Testing

The suite runs against Postgres, both locally (any reachable server through
`DATABASE_*` environment variables) and in CI.

The harness (`Tests/AppTestSupport/TestUtilities.swift`) migrates once per
test process into a template database, then clones it per test with
`CREATE DATABASE ... TEMPLATE ...`. Each test bundle is its own process and
builds its own pid-named template. `withApp { app in ... }` boots through
`configure()` against the clone and tears down with `shutdownForTesting()`,
which drops it.

The fixtures are `package` rather than `internal` because `AppTestSupport` is
a separate module: it `@testable import`s `App` and re-exports its internal
types at package visibility. `BaseTestCase` stays in `AppIdentityTests`
because `package` classes cannot be subclassed across modules.

Authorization tests run through the real `AuthorizationMiddleware` and the
real Cedar evaluator against `role_bindings` rows the tests create; there is
no permissive mock. Sweeps are `internal` rather than `private` so tests can
drive a pass directly, and the maintenance interval is injectable.
`TestDataBuilder` creates users, organizations, projects, VMs and sandboxes.
`SchemaMigratorTests` and the per-migration `*MigrationTests` cover the
migration phase.

## Observed-inventory blast-radius guard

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
deletions the agent was asked for and has finished, or found already done.
The guard drops a row from both sides of its count when that row is
terminating and the confirmation covers its current generation. A confirmation
for a live row, an older generation, or another resource kind changes nothing.
This lets an agent that restarted between finishing a teardown and reporting it
leave quarantine. The baseline report right after such a restart is still
refused, because the agent has not yet seen what it was asked to delete; its
report after the first desired-state sync clears the condition. An agent that
does not send `confirmedAbsences` gets no such exemption.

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
Helm accepts them through `extraEnv`.

This guard preserves `agent.absent` finalizers before the reap path can release
data-volume associations or cascade away VM interfaces/checkpoints. It also runs
before observed-volume absence can delete replica records. Physical OVN/RBD
cleanup is owned by agent convergence, which a missing-manifest agent
quarantines.

## VM exec from the CLI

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

## Guest configuration controls

`VM.guestConfig` persists the validated shared guest-configuration model as
optional JSON.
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

`StoredGuestConfigEvidence` persists the shared guest observation, reporting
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
The terminal guest generation is projected back into desired state,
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
for the shared model's bounded content/path payload; semantic limits come
from the shared validator.

## Recorded fleet commands

`strato vm run --selector 'project=<uuid>,environment=production,label:role=web' -- <argv>`
resolves an intersection of filters. `ids=<uuid;uuid>` selects an explicit list.
`label:` and `annotation:` terms take the same forms as
[a list's `filter`](../api-reference.md#finding-resources-by-label), can be
repeated, and all have to match; a value can't contain a comma here. `tag:` is
the older name of `annotation:`. Environment, label and annotation filters
require a project; unknown, empty and oversized selectors, and a repeated
`project`, `environment` or `ids`, fail closed. Resolution is capped at 100
targets and filters in PostgreSQL. The filters narrow a query and confer no
permission.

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

## Bounded workload log delivery

When Loki is configured, VM and sandbox log ingestors each own a 4 MiB FIFO
with at most 4,096 entries. The budget includes all retained message strings,
agent identity, and a 128-byte per-entry allowance. Overflow evicts oldest;
an entry larger than the budget is rejected without evicting useful lines.
These are lossy workload logs: shedding never closes the authenticated agent
socket or affects exec/console sessions. Cached negative ownership answers are
rejected before enqueue. One serial worker checks all cache misses of a batch
together: one query for the workloads, and one for agents that no longer have a
socket on this replica. Answers live 30 seconds. The cache holds at most 1,024
pairs; when it is full, a new pair replaces an expired or else a random one, so
somewhat more active pairs than that still mostly hit. A check that fails drops
the lines it was for, but isn't cached as an answer. Resource IDs over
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
across replicas. Drop reasons distinguish overflow, unowned, failed ownership
check, backend unavailable, failed push, and shutdown. Payload estimates bound
retained queue data rather than claiming an exact allocator/RSS measurement. A
non-cooperative injected push closure can retain one active batch until it
returns; production uses the HTTP client's deadline and task cancellation.
