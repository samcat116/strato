# Scheduler

`SchedulerService` chooses the agent (hypervisor node) that hosts a new VM,
sandbox or local volume. This page covers the placement flow, the hard
constraints, the scoring strategies, reservations, and how failures surface.

## Placement flow

| Component | File | Role |
|---|---|---|
| `SchedulerService` | `control-plane/Sources/App/Services/SchedulerService.swift` | Filtering, strategies and reservation. Registered at boot with `app.useScheduler`; read as `app.scheduler` |
| `WorkloadPlacementService` | `control-plane/Sources/App/Services/WorkloadPlacementService.swift` | Reads `SchedulableAgent` candidates from the database, calls the scheduler, and persists the placement |
| `HostRanking` | `control-plane/Sources/App/Services/HostRanking.swift` | The SQL that [orders hosts](#how-many-hosts-are-read), so that a placement reads only the first ones |
| `VMCreationWorkflow` | `control-plane/Sources/App/Workflows/VMCreationWorkflow.swift` | Calls `app.workloadPlacement.createVM()` in the background after the create request has been accepted |

```
POST /api/vms  →  202 Accepted
    ↓ (background)
WorkloadPlacementService.createVM()
    ↓
HostRanking.next(32) — the next hosts in the strategy's order
    ↓                    ↑ while an unread host could be the better choice
SchedulerService.reserveAgent()
    ↓
VM.hypervisorId = agentId, saved
    ↓
syncDesiredState(agentId) — rings the agent's desired-state doorbell
    ↓
The agent's reconciler converges on the new VM
```

Once the placement is persisted, the VM is part of the chosen agent's desired
state. The doorbell wakes a parked poll for low latency; reconnects and
unconditional refetches carry the VM until the agent converges.

Placement state is database-backed: `vm.hypervisorId` records each placement
and candidates are rebuilt for every decision. No replica holds placement
state in memory.

Each VM placement attempt holds a per-VM `vm_placement` advisory session lock
across planning, reservation, and commit or rollback, so a losing or stale
attempt cannot release another attempt's reservation. All placement SQL uses
the pinned connection, and doorbells ring after the lock is released. Planning
rereads current intent: metadata and sizing edits accepted while placement is
queued are kept, and a delete prevents placement.

## Selection

1. Read online agents that [serve the workload's project](#who-an-agent-serves)
   from the database, [as many as needed](#how-many-hosts-are-read).
2. Filter by the [hard constraints](#hard-constraints), in order. Each stage
   throws its own error when it eliminates every candidate.
3. Keep the agents whose available CPU, memory and disk cover the request.
4. Apply the [strategy](#strategies) to the remaining agents.

### Who an agent serves

An agent takes workloads only from the organization or folder it is enrolled
for. A project is served by the agents of its organization and of every folder
above it, never by those of another organization or of a folder beside it. An
agent without an owner serves nobody.

This is a security boundary, not a preference. A host can read everything
placed on it, including environment variables, registry credentials and disks,
and an organization's admins can enroll hosts of their own. So every choice of a
host starts from `OrganizationScope.containing(projectID:on:)`
(`Models/OrganizationScope.swift`), through `serving(projectID:on:)` for loaded
rows, `owned(by:)` for a query, or the condition in `HostRanking`: VM
and sandbox placement, local volumes, the client that manages a Ceph volume or
an image's base in a pool, and the target of a live migration.

Agents that serve a project but fail a constraint below are never replaced by
agents that don't serve it. With none left, placement fails with
`noAvailableAgents`. What is already placed stays where it is, also when its
project or host changes organization.

### How many hosts are read

Loading a host is the expensive part of a placement: its row is large, and its
presence and provisional keys come from Valkey. So a placement asks PostgreSQL for
the 32 hosts that the strategy prefers, and loads only those. PostgreSQL still
looks at every host for the order, but returns an ID and a load for each of the
first ones.

The choice is the one that loading all hosts would give:

- The SQL leaves out only hosts that the scheduler would refuse too: wrong
  owner, site, architecture, storage pool or equipment, or not enough room
  before reservations. `filterEligibleAgents` stays the judge of the hosts it
  gets, because not every rule is in the SQL.
- The load in SQL is `SchedulableAgent.overallUtilization`, from the same
  sources, without reservations. Those can only add load. So once the best host
  read so far, with its reservations, is no more loaded than the last one read,
  no unread host can be better. Otherwise the next 64 are read, then 128 and so
  on. A burst of creates does this, because its reservations push the first
  hosts down.
- When none of the hosts fits, all hosts that serve the project are loaded. The
  [reason of a failure](#how-placement-failures-surface) depends on all of them.

| Strategy | Hosts read |
|---|---|
| `least_loaded` | The least loaded first |
| `random` | In random order, until one fits |
| `best_fit`, `round_robin` | Always all. A reservation can make any host the fullest, and round robin counts through all that fit |

Restoring a sandbox from a snapshot and migrating a VM also read all hosts,
because they compare details that only the full rows have. A new VM's default
CPU type reads hosts 32 at a time until one offers the configured type.

A new rule for hosts goes into `filterEligibleAgents`. Add it to `HostRanking`
too when it is a plain column, or placements pass over many hosts in vain. A new
source of capacity has to go into both `ResourceAdmissionService.capacity` and
`HostRanking`; the test "The database ranks hosts by the same load as the
scheduler" compares them.

### Hard constraints

Hard constraints are never relaxed. A workload that cannot be placed fails
with a specific error instead of landing on an agent that would run it
differently from what was requested. In filter order:

| Constraint | An agent is eligible when | Error |
|---|---|---|
| Resource class site | It is in the site of the workload's [resource class](./resource-classes-contract.md), which must not conflict with network site pinning | `resourceClassAdmissionRefused` |
| Online | Its status is `online` and it serves the project | `noAvailableAgents` |
| Takes new work | Nobody has [closed it to new work](../deployment/agents.md#emptying-a-host) | `noAvailableAgents` |
| Site pinning | It is in the site that one of the VM's networks is pinned to. Linux workloads also need that site's OVN fabric; native Apple workloads use NAT and keep only the same-site constraint | `siteUnsatisfied` |
| Hypervisor | It reported the workload's hypervisor backend as available at registration | `unsupportedHypervisor`, or `noUsableHypervisors` when no online agent reports any backend |
| Sandbox runtime | Sandboxes only: it advertised the sandbox runtime (Firecracker and KVM usable, sandbox guest base image installed for the host's CPU). Firecracker support alone does not qualify | `sandboxRuntimeUnsatisfied` |
| Sandbox networking | Sandboxes with a NIC only: it advertised sandbox networking (OVN, the jailer the NIC's namespace belongs to, and a guest image that configures the interface) | `sandboxNetworkingUnsatisfied` |
| Sandbox disk size | Sandboxes that request a root disk size only: it supports one | `sandboxDiskSizeUnsatisfied` |
| vTPM | VMs that request a TPM only: it has a usable swtpm | `vtpmUnsatisfied` |
| vsock | VMs that enable a Strato guest daemon only: its host exposes vhost-vsock | `vsockUnsatisfied` |
| Guest identity | VMs that enable the identity daemon only: it supports guest identity | `vmGuestIdentityUnsatisfied` |
| Architecture | When the guest architecture is known: its host architecture matches. Agents with unknown architecture are excluded | `architectureMismatch` |
| CPU type | It offers the VM's [CPU type](../guide/cpu-types.md). `host` is met by every agent | `cpuTypeUnsatisfied` |
| Inter-VM networking | VMs that need VM-to-VM networking only: it is OVN-backed, not user-mode (SLIRP) | `networkCapabilityUnsatisfied` |
| Metadata service | VMs whose first boot fetches from the metadata service only: it advertises that service | `metadataServiceUnsatisfied` |
| Burstable admission | Burstable workloads only: it proved it can enforce burstable limits and is not under pressure | `resourceClassAdmissionRefused` |
| Resources | Available CPU, memory and disk cover the request | `insufficientResources` |

Secure Boot and the graphics console need no host capability: firmware is
resolved on the agent, and a QEMU built without VNC fails the create loudly.

Sandbox networking is refused rather than degraded because an agent without it
would boot the sandbox with no interface while the API kept reporting the
address IPAM allocated. A vTPM is refused for the same reason: on a host
without swtpm the guest silently boots without the device.

An agent that reports no usable hypervisor backend stays registered but is
never eligible.

### Strategies

| Strategy | Selects | Suits |
|---|---|---|
| `least_loaded` (default) | The agent with the lowest utilization, weighted CPU 40%, memory 40%, disk 20% | Even load and headroom on every agent |
| `best_fit` | The agent with the least remaining capacity (bin packing) | Consolidation; keeps some agents free for large VMs |
| `round_robin` | Agents in turn, regardless of load | Simple, predictable distribution |
| `random` | A random eligible agent | Development and testing |

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `SCHEDULING_STRATEGY` | `least_loaded` | Default strategy: `least_loaded`, `best_fit`, `round_robin` or `random` |
| `DEFAULT_VM_CPU_TYPE` | `x86-64-v3` | [CPU type](../guide/cpu-types.md) of new x86 QEMU VMs that name none: `x86-64-v2`, `x86-64-v3`, `x86-64-v4` or `host` |

`WorkloadPlacementService.createVM` also accepts a `strategy:` argument that
overrides the default for one placement.

## Placement reservations

VM creation uses `reserveAgent`, live migration `selectAndReserveAgent`, and local-volume creation uses
`VolumeService.selectAndReserveVolumeAgent`. All wrap selection in a
reservation held in Valkey (`CoordinationService`), which closes the race
where two concurrent creates both see the same free capacity:

1. Before selection, each agent's reported availability is reduced by its
   active reservations (`resv:agent:{agentId}:*`) — capacity claimed by
   placements in flight that the agent's reports do not reflect yet.
2. After selection, the workload's resources are reserved atomically. A Lua
   script sums existing reservations, checks that the new one fits, and writes
   it in one step, so exactly one of two concurrent creates wins.
3. If the reservation loses the race, selection re-runs with fresh data. The
   full agent drops out in the resource filter, and the create lands elsewhere
   or fails with `insufficientResources`.

VM and sandbox placement rechecks capacity under the agent row lock. The
assignment and a matching charge in `agent_resource_admissions` commit together.
The caller releases the Valkey key after commit or rollback. A 120-second TTL
clears a key left behind by a crash. Standalone local volumes keep their own
keys until the volume is accounted for or creation fails. After reserving,
volume selection rereads the host's durable disk capacity. If it fell while
the volume was acquiring its key, selection releases the key and retries
with the lower limit.

A VM can appear in inventory while its image is downloading, before the agent
has claimed any CPU or memory. Each complete, ordered resource report gives
the CPU micro-units and effective memory it counted for each VM and sandbox.
Local boot disk bytes come from the volume entry. Ceph boots and sandbox
placement request no local disk here. PostgreSQL charges only the remainder
in each dimension. A provisional agent charge can disappear on failure, so
the next report recomputes that remainder until the footprint has settled.
If a guaranteed VM shrinks before its first create settles, the original
compute charge remains until a complete report covers the original size or
proves the new one. The latter requires a successful observation of the
current generation on the assigned host, with CPU and effective memory
covering the committed sizing, including hot-add headroom and overhead.
Missing per-entry amounts give no credit. The local boot volume still
settles independently. A burstable shrink retains its admitted grant, and
pending burstable growth still requires its own enforcement acknowledgement.

Upgrade agents first. Agents without per-entry amounts supply no credit
against a new placement charge, so capacity can appear lower until an
upgraded agent sends a complete report. Agents that lack ordered resource
reports altogether cannot retire these charges and can lose scheduling
eligibility on reconnect. Existing assignments are not backfilled.

Replace all control-plane replicas together as described in
[multi-replica deployment](./multi-replica.md). Before reverting to a build
that predates placement charges, pause new assignments and verify that
pending placements have drained. An older writer can discard the placement
list when it rewrites the admission row.

A live migration reserves its target the same way. That reservation lasts as
long as the move may take, because the target reports nothing for the VM until
it arrives. The candidates are first narrowed to agents that can take the VM:
same site, a CPU that suits the VM's type, and live-migration and Ceph support.

If Valkey is unavailable, selection proceeds without a key. The database
still serializes VM and sandbox assignments. The agent checks capacity again
before admitting local work.

## How placement failures surface

VM create is asynchronous. The controller answers **202 Accepted** with the VM
and the generation it is converging on before placement runs. A
`SchedulerError` in the background marks the VM `degraded` with the
scheduler's reason; the client sees it in the VM's `conditions`, never as a
synchronous error.

If session-lock cleanup fails after the placement commits, the placement
stands: the failure is logged and counted, the database connection is
discarded, and the doorbell still rings.

### Retrying a failed placement

`POST /api/vms/{id}/retry-placement` requires `vm:start`. It accepts only a
failed VM with no active convergence deadline, no assigned host and one
unplaced boot volume. It reuses the VM, its NICs, IP allocations, identity and
boot volume.

- The acceptance transaction locks and refreshes the VM, advances its
  generation and records one create-attempt event. It also locks the boot
  volume, advances its generation and renews its create deadline, so an
  expired original budget cannot immediately fail the new attempt.
- Concurrent unkeyed retries are refused after that advance. An
  `Idempotency-Key` replay returns the original acceptance.
- Metadata edits after the failure do not lose retry eligibility. A pending
  retry's deadline prevents overlap.
- The caller follows the new generation's `conditions`, then starts the VM if
  its desired power state is shutdown.

The accepted convergence deadline identifies the attempt. A later deadline, a
delete or a committed placement fences an old worker out of recording a
failure, and the placement transaction rechecks the deadline before commit, so
a worker cannot provision after a terminal timeout or take over a newer retry.
A stale reservation is released under the per-VM placement lock. The
operations API attributes a newer failure to an older accepted target only
while that target is unobserved.

## Observability

The scheduler logs each decision with the strategy, the selected agent and its
capacity. Every decision also runs inside a `scheduler.select_agent` span
(strategy, candidate count, selected agent, outcome), and
`Telemetry.recordPlacement` emits the same outcome and duration as metrics, so
placement failures are alertable without traces. These cover one decision over
hosts that are already loaded. The whole placement has
[its own metrics](../deployment/observability.md#control-loop-scheduler-reconciliation):
its duration, the hosts and reservations it read, and its retries.

## Host memory accounting

The agent reports `HostMemoryAccounting`: `physicalBytes`, `hostReservedBytes`,
`workloadEffectiveBytes`, and `remainingAllocatableBytes`. The last operand is
`max(0, physical - host reserve - workload effective)`; an unknown inventory
reports zero remaining bytes. `AgentResources.totalMemory` remains physical and
`availableMemory` is already net of both reservations. Placement subtracts only
pending database and coordination charges from that available value.

`WorkloadMemoryReservation` defines each workload commitment. QEMU reserves its
architecture-aligned virtio-mem region plus the host's configured QEMU allowance
(default 512 MiB). Firecracker VMs and sandboxes reserve current guest RAM plus
128 MiB. Ordinary Firecracker VMs launch unjailed and share the agent
cgroup; their 128 MiB is a budgeting allowance, not an enforced process
ceiling. Sandboxes use the same allowance as their jailer's memory ceiling.
Tenant quota continues to count guest memory.

`host_memory_reserve_mb` defaults to 1024 MiB and accepts nonnegative values.
The agent applies configuration at startup. Reserve changes affect new placement,
creates, boots, and positive growth; they do not restart, resize, or migrate
running guests. Capacity blocked by other workloads or the configured reserve
remains retryable at the same generation. An individual footprint
larger than physical capacity remains permanent.

Manifests retain QEMU's realized **guest** reservation. Overhead is added when
accounting, so adoption and backend inventory reconciliation take the larger
per-workload reservation rather than adding the same domain twice. Provisional
claims use effective bytes and retire after the durable manifest commit. Exact
per-workload inventory absorbs any claim growth already observed by the backend,
so publication before manifest commit does not charge the same workload twice. The
control plane exports `strato_agent_memory_{physical,host_reserved,workload_effective,remaining_allocatable}_bytes`
from the agent's report; all operands also appear in memory admission refusals.
