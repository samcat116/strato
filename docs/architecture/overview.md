# Strato Architecture

Strato is a distributed private cloud platform. This page is the top-level
map: the components, the core control loop, and pointers to the pages that
cover each subsystem in depth. The [document index](#document-index) lists
them all.

## Components

Three independently built Swift packages plus a frontend:

- **Control plane** (`control-plane/`, Vapor 4 + Fluent/PostgreSQL) — owns
  the JSON API, the database, the scheduler, authorization, and the agent
  connection. Code map: [control-plane](./control-plane.md).
- **Agent** (`agent/`) — runs on every hypervisor node; connects out to the
  control plane and manages VMs and sandboxes through hypervisor drivers
  (QEMU/libvirt and Firecracker on Linux, Apple Virtualization on macOS). Code
  map: [agent](./agent.md).
- **Shared** (`shared/`, StratoShared) — the wire protocol and DTOs both
  sides speak. Reference: [wire-protocol](./wire-protocol.md).
- **Frontend** (`control-plane/web/`, Next.js) — a separate
  `strato-frontend` service consuming the JSON API. Code map:
  [frontend](./frontend.md).

```
┌─────────────┐   JSON API   ┌──────────────────┐  mTLS (SVID)  ┌───────────────┐
│  Frontend   │ ───────────▶ │  Control plane   │ ◀──────────── │    Agent      │
│  (Next.js)  │              │  (Vapor)         │  /agent/*     │  (per node)   │
└─────────────┘              │                  │               │               │
                             │  PostgreSQL ◀────│── truth       │  QEMU         │
                             │  Valkey     ◀────│── coordination│  Firecracker  │
                             │                  │               │  OVN/OVS      │
                             └──────────────────┘               └───────────────┘
```

Agents always dial the control plane, never the reverse, so hypervisor nodes
need no inbound connectivity.

## Desired state and reconciliation

The control plane is declarative, not imperative:

- The database stores each VM's **desired state** (`running`, `shutdown`,
  `paused`, `absent`) and each sandbox's (`running`, `stopped`, `absent`)
  alongside its observed status. API mutations update desired state; agents
  converge on it.
- Each agent gets a full, authoritative `DesiredStateMessage` covering its
  VMs, sandboxes, volumes and logical networks. Each desired record carries a
  monotonic **generation** counter that guards against reordering. Syncs are
  level-triggered and safe to drop or replay. Image download URLs are
  control-plane-relative paths the agent fetches over SVID mTLS, so nothing in
  a sync expires.
- The agent **fetches** that sync by long-poll (`GET /agent/desired-state`).
  A mutation rings a contentless broadcast doorbell so a parked poll answers
  immediately. The agent also refetches unconditionally on a slow timer, which
  is the correctness invariant behind every optimization in the path.
- The agent-side reconciler diffs observed against desired and converges
  through per-workload serial lanes, then reports observed state back,
  including the generation it converged toward and any convergence error.
  Absence from an observed-state report is what confirms a deletion.

The protocol contract (generations, level-triggered semantics, capability
negotiation) is specified in [wire-protocol](./wire-protocol.md), the
agent-side engine in [agent](./agent.md), and the control-plane side in
[control-plane](./control-plane.md).

Nothing is an imperative agent command. Snapshots and checkpoints are desired
artifacts: an artifact's existence is a state even though capturing it is an
action. VM restart and VM or sandbox restore are monotonic nonces that the
agent applies once against its own durable record.

### Datastore rewind

VM and sandbox observations are checked against the locked current row. An
observed or failed generation above that row's desired generation is rejected
before any status, guest evidence, suspension state or convergence effect is
applied, and the resource exposes a degraded diagnostic. Its desired state,
generation, deadline, and reboot and restore nonces are kept.

::: warning
This detects conflicting histories after a datastore restore; it does not
recover from them. An agent may hold newer generations and nonces in its
manifest and ignore the restored intent, and restarting the agent does not
erase them. Operators must reconcile the database and agent histories before
resuming mutations. Resetting counters or adopting the agent's generation is
not a supported recovery procedure.
:::

## Async resource mutations

VM, sandbox, volume and snapshot lifecycle endpoints write the desired-state
change and return **202 Accepted** with
`{resource, targetGeneration, mutationId}`. Clients refetch the resource and
read its `conditions` block:

- **Done** once the owning agent has confirmed `targetGeneration` and the
  desired state is satisfied.
- **Failed** when a `degraded` reason names that same generation.

The two are mutually exclusive. A failure soon leaves the resource, because
the control plane abandons the failed intent at a new generation and syncs the
agent at once; `GET /api/operations/:id` with the `mutationId` keeps the
verdict and its reason. A **stuck-convergence sweep** degrades a resource that
misses the deadline the mutation stamped, and runs lock-free on every replica.

There is no "operation already pending" refusal: desired state is
level-triggered, so overlapping mutations converge on the last write.

The same transaction appends a `resource_events` row — who mutated what, to
which target generation. The table is append-only, enforced by a database
trigger, and is never swept. It also records completion for a **delete**: a
delete succeeds by its resource ceasing to exist, which the resource cannot
report, so the reap appends a terminal event. A failure appends one too, with
its reason. `GET /api/operations/:id` is a read-only view synthesized from
`resource_events` and the resource's conditions.

## Multi-replica control plane

Multiple control-plane replicas are supported. PostgreSQL is the only source
of durable truth. **Valkey** holds ephemeral coordination state (agent
presence, placement reservations, singleton sweep locks), and the system fails
open if it is unavailable: agents still converge on their own refetch. A
mutation on any replica publishes a contentless **doorbell** on one fleet-wide
channel; every replica checks whether it holds that agent's parked poll, and
at most one does. Details: [multi-replica](./multi-replica.md).

## Scheduler

`SchedulerService` places workloads on agents with the strategies
`least_loaded` (default), `best_fit`, `round_robin`, and `random`
(`SCHEDULING_STRATEGY`). Only online agents that satisfy the workload's hard
constraints (hypervisor, [CPU type](../guide/cpu-types.md), site, and others)
and have sufficient resources are candidates. Valkey reservations prevent
double-booking across replicas. Details: [scheduler](./scheduler.md); how a
workload's [resource class](./resource-classes-contract.md) changes what it
reserves is covered there.

## Workload types

- **VMs** — long-lived machines on QEMU/KVM, Firecracker or Apple
  Virtualization, built from images with typed artifacts.
- **Sandboxes** — fast, disposable Firecracker microVMs booted from OCI
  images, with their own API surface and data model, TTL and auto-expiry,
  interactive exec, and [suspension](./sandbox-suspension.md). Details:
  [sandboxes](./sandboxes.md).

On the agent, both route through a **hypervisor driver registry** keyed by
`HypervisorType`, so adding a backend is one registration. A persisted
manifest tracks which backend owns each workload; it survives restarts and
lets the agent re-adopt orphans.

## Networking

Each NIC is a `VMNetworkInterface` row (network name, MAC, MTU, stable
device name, ordered by index) with per-family address rows. **The control
plane does IPAM**: static IPv4/IPv6 addresses are allocated from a
`LogicalNetwork`'s subnets and passed to the agent. On the agent, a network
orchestrator resolves specs into typed attachments consumed by the hypervisor
drivers. Linux nodes use OVN/OVS; macOS nodes use NAT without an overlay.
Details: [networking](./networking.md).

Name resolution is a separate, control-plane-owned model: project-scoped
`DNSZone`s attach many-to-many to logical networks, and each network may name
one as the zone its VMs register into. A zone's contents are derived records
(VM hostname → allocated addresses, plus PTR) unioned with user-written
records, assembled on demand and never stored. Details: [dns](./dns.md).

## Storage and images

Agents implement a `StorageBackend` protocol with two backends: the local
filesystem (with qemu-img) and Ceph RBD. The agent owns all paths, and the
control plane stores what the agent reports. A single `materializeDisk` path
converts any image to the format the hypervisor asked for. Snapshots and
checkpoints are **desired artifacts**: durable nouns the owning agent
enumerates and converges on, with retention answered by an absolute expiry and
a sweep. Details: [storage](./storage.md).

Images have an architecture and a set of typed artifacts (`diskImage` for
QEMU; `rootfs`, `kernel` and `initramfs` for Firecracker and direct boot),
each with format, checksum and size. Agents filter artifacts by supported
backend and host architecture, and download them over the Envoy mTLS listener
authenticated by their SPIFFE SVID.

## Identity: authentication, authorization, and the org hierarchy

### Authentication

- **People** sign in with **WebAuthn passkeys** (swift-server/webauthn-swift)
  and Vapor sessions. Optional **OIDC** providers federate sign-in, **SCIM**
  provisions users and groups, and a Shared Signals (SSF) receiver handles
  revocation events.
- **Programs** use **API keys** (bearer tokens, optionally restricted to an
  action list and a subtree). The CLI uses an OAuth device grant.
- **Agents** use SPIFFE/SPIRE-issued mTLS terminated by Envoy in front of the
  control plane; there is no other agent authentication path. The listener
  prefers **X25519MLKEM768**, a hybrid post-quantum key exchange, so a
  recorded handshake cannot be decrypted later by a quantum computer, while
  the classical X25519 half keeps the connection safe if ML-KEM is broken. It
  needs Envoy >= v1.39.0.
- **Guests** (VMs and sandboxes) get SPIFFE identities of their own; see
  [guest-identity](./guest-identity.md).

### Authorization (built-in Cedar IAM)

Authorization is a built-in IAM system evaluated **in-process** by an
embedded [Cedar](https://www.cedarpolicy.com/) policy engine — there is no
external authorization service. Postgres is the only authorization store
(policies, the resource tree), which makes grants
transactional with the resources they protect. Access derives from walking
up the resource hierarchy — `organization` → folder (`organizational_unit`
on the wire) → `project` → resource. Explicit `forbid` beats explicit `permit`
beats default deny. The full design, with decision logging, is in
[iam](./iam.md).

Integration points:

- `AuthorizationMiddleware` (registered globally, tests included) is
  **structurally default-deny**. Every route falls into exactly one class
  (public allowlist, login-only, resource-mapped, or handler-checked), an
  unclassified route fails boot, and an unmatched path is denied.
- Checks funnel into `IAMAuthorizer`. Handlers use `req.can` /
  `req.authorize` for per-object checks. System admins are allowed by a
  tier-1 policy inside the evaluator, not by a bypass.
- **Policies** say what is allowed or blocked, for whom, where and until when.
  `viewer ⊂ operator ⊂ editor ⊂ admin` are nested sets of permissions, and a
  place is an organization, folder, project or single resource. Creating a project or an organization makes the
  creator its admin; creating anything inside a project grants nothing.
- **Blocks** inherit downward, win over every allow, and bind system admins
  like everyone else.
- Every decision lands in the decision log, and the **can-i / who-can** API
  (`/api/authorization/*`) answers hypothetical and reverse queries.

### Hierarchy, groups, and quotas

Organization → optional nested **folders** (materialized
path/depth) → projects (with environments). **Groups** — optionally
SCIM-provisioned — grant access. **Resource quotas** (vCPU, memory,
storage, VM count, sandbox count, and an optional volume count; optionally
per-environment) attach at org, folder, or project level and are enforced on VM,
sandbox and volume create/delete, including volume clone, resize and snapshot.
Sandboxes draw from the same vCPU/memory pools as VMs, and volumes
from the same storage pool as VM disks.

## Observability

The control plane emits OTLP metrics, logs, and traces via swift-otel
(`OTEL_METRICS_ENABLED` / `OTEL_LOGS_ENABLED` / `OTEL_TRACES_ENABLED`). The
Helm chart ships an OTel collector that exports metrics to Prometheus (a
remote-write to the bundled instance, plus a scrape endpoint) and traces to
a configurable OTLP endpoint; collected logs go to the debug exporter. The
Compose deployment sends metrics to its own Prometheus over OTLP, leaves log and
trace export off, and runs Loki directly. Both deployments use the same alert rules
(`deploy/compose/prometheus/strato.rules.yml`). VM and
sandbox console/workload logs flow from agents over the WebSocket and are
pushed to Loki. Audit events fan out to the database and optional external
backends, with retention pruning.

## Deployment shapes

- **`deploy/compose/`** — the supported single-host production deployment
  (published images, generated secrets).
- **`deploy/helm/strato-control-plane/`** — the supported Kubernetes deployment.
- Agents are updated from the control plane; see
  [agent-updates](./agent-updates.md).

## Document index

| Document | Covers |
|---|---|
| [control-plane](./control-plane.md) | Control-plane code architecture: boot, services, request lifecycle, convergence, agent connection, sweeps, testing |
| [agent](./agent.md) | Agent code architecture: targets, driver registry, reconciler, storage, networking |
| [wire-protocol](./wire-protocol.md) | The agent protocol: envelope, capability negotiation, message catalog, reconciliation contract |
| [frontend](./frontend.md) | Next.js app structure, data layer, mutation watching, authentication flow |
| [scheduler](./scheduler.md) | Placement constraints, strategies, reservations, host memory accounting |
| [multi-replica](./multi-replica.md) | Running multiple control-plane replicas: state ownership, doorbells, failure behavior |
| [idempotency](./idempotency.md) | `Idempotency-Key` semantics and the supported routes |
| [webhooks](./webhooks.md) | User-managed event notifications: event catalog, signing, transactional outbox |
| [sandboxes](./sandboxes.md) | OCI-image Firecracker microVMs |
| [sandbox-suspension](./sandbox-suspension.md) | Suspending a stopped sandbox to a checkpoint, waking it, idle suspension |
| [resource-classes-contract](./resource-classes-contract.md) | Guaranteed and burstable workload classes: placement, admission, accounting |
| [burstable-runtime](./burstable-runtime.md) | How agents apply and verify cgroup limits for burstable workloads |
| [networking](./networking.md) | OVN/OVS design, IPAM, security groups, floating IPs, BGP |
| [dns](./dns.md) | Zones, hostnames, record assembly, and where records are realized |
| [storage](./storage.md) | Image storage, `StorageBackend`, volumes, snapshots, storage pools |
| [iam](./iam.md) | Cedar-based authorization: resource tree, tiers, policies, enforcement |
| [guest-identity](./guest-identity.md) | SPIFFE identities for VMs and sandboxes: JWT-SVIDs and X.509 certificates |
| [agent-updates](./agent-updates.md) | Operator-triggered and fleet-wide agent updates |
| [agent-dependency-management](./agent-dependency-management.md) | How agents observe host software and how that gates placement |
