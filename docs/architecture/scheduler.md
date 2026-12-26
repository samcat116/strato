# VM Scheduler Service

The Scheduler Service is responsible for intelligently placing VMs on hypervisor nodes (agents) based on resource availability, load distribution, and configurable scheduling strategies.

## Overview

When a new VM is created, the Scheduler Service analyzes all available agents and selects the optimal hypervisor to host the VM. The scheduler considers:

- **Resource Availability**: CPU, memory, and disk capacity
- **Agent Health**: Only online agents are considered
- **Hypervisor Support**: Only agents that reported the VM's hypervisor (QEMU or Firecracker) as available are considered. Agents probe each backend at registration (binary executable, and KVM/HVF accessibility for acceleration) and report the results; an agent that reports no usable backend stays registered but is never eligible for placement.
- **Load Distribution**: Current VM count and resource utilization
- **Scheduling Strategy**: Configurable algorithm for placement decisions

## Architecture

### Components

1. **SchedulerService** (`control-plane/Sources/App/Services/SchedulerService.swift`)
   - Core scheduling logic and strategy implementations
   - Registered as an Application service
   - Accessible via `req.scheduler` in request handlers

2. **Placement Service** (`control-plane/Sources/App/Services/WorkloadPlacementService.swift`)
   - Builds `SchedulableAgent` candidates from the database
     (`schedulableAgentsFromDatabase()`)
   - Calls scheduler during VM creation
   - Persists hypervisor assignment to database

3. **VMController Integration** (`control-plane/Sources/App/Controllers/VMController.swift`)
   - Invokes `workloadPlacement.createVM()` with database context
   - Properly persists `hypervisorId` field in VM model

### Data Flow

```
VM Creation Request
    ↓
VMController.create()
    ↓
WorkloadPlacementService.createVM()
    ↓
WorkloadPlacementService.schedulableAgentsFromDatabase()
    ↓
SchedulerService.selectAgent()
    ↓
[Scheduling Strategy Algorithm]
    ↓
Selected Agent ID
    ↓
VM.hypervisorId = agentId
    ↓
Save to Database
    ↓
syncDesiredState(agentId) — ring the agent's desired-state doorbell
    ↓
Agent reconciler converges on the new VM
```

There is no imperative create message: once the placement is persisted, the
VM is part of the chosen agent's desired state. The immediate doorbell wakes a
parked poll for low latency; reconnect and unconditional full refetches keep
carrying it until the agent's reconciler converges.

### Retrying a failed initial placement

`POST /api/vms/{id}/retry-placement` requires `vm:start` and accepts only a
failed VM with no active convergence deadline, no assigned host and one
unplaced boot volume. Metadata edits can advance the generation after failure
without losing retry eligibility; a pending retry's deadline prevents overlap.
It reuses the existing VM, NICs, IP allocations, identity and boot volume.
The acceptance transaction locks and refreshes the VM, advances its generation
and records one create-attempt event. Concurrent unkeyed retries are refused
after that advance; `Idempotency-Key` replays return the original acceptance.
The caller follows the new generation's `conditions`, then starts the VM if
its preserved desired power state is shutdown.
The same acceptance transaction locks the existing boot volume, advances its
generation and renews its create deadline. An expired original budget or
terminal boot-volume failure cannot immediately fail the new attempt, and a
sweep that selected the old generation cannot settle the renewed one.

VM placement attempts use a per-VM `vm_placement` advisory session lock across
planning, reservation and commit or rollback. This keeps a losing or stale
attempt from releasing another attempt's reservation across replicas. All
placement SQL reuses the pinned connection, and doorbells run after its
release. Planning rereads current intent: metadata and sizing edits accepted
while placement is queued are retained, and deletion prevents placement.

## Scheduling Strategies

The scheduler supports multiple strategies, each optimized for different use cases:

### 1. **Least Loaded** (Default)
- **Strategy**: `least_loaded`
- **Algorithm**: Selects the agent with the lowest overall resource utilization
- **Calculation**: Weighted average of CPU (40%), memory (40%), and disk (20%) utilization
- **Use Case**: Load balancing, performance isolation, evenly distributed workloads
- **Benefits**: Prevents hotspots, maintains headroom on all agents

### 2. **Best Fit** (Bin Packing)
- **Strategy**: `best_fit`
- **Algorithm**: Packs VMs onto agents with the least remaining capacity
- **Calculation**: Selects agent with minimum remaining capacity score
- **Use Case**: Resource consolidation, cost optimization, maximizing density
- **Benefits**: Minimizes fragmentation, leaves some agents completely free for large VMs

### 3. **Round Robin**
- **Strategy**: `round_robin`
- **Algorithm**: Distributes VMs evenly across all agents in circular fashion
- **Use Case**: Simple fair distribution, testing environments
- **Benefits**: Predictable, equal distribution regardless of actual load

### 4. **Random**
- **Strategy**: `random`
- **Algorithm**: Randomly selects from available agents
- **Use Case**: Development, testing, chaos engineering
- **Benefits**: Simple, unpredictable for testing failure scenarios

## Configuration

### Default Strategy

Set the default scheduling strategy via environment variable in your deployment configuration:

```bash
# In docker-compose.yml or Kubernetes ConfigMap
SCHEDULING_STRATEGY=least_loaded  # Options: least_loaded, best_fit, round_robin, random
```

If not specified, defaults to `least_loaded`.

### Default CPU Type

`DEFAULT_VM_CPU_TYPE` is the [CPU type](../guide/cpu-types.md) of new x86 QEMU VMs
that name none: `x86-64-v3` (default), `x86-64-v2`, `x86-64-v4` or `host`.

### Runtime Strategy Override

You can override the strategy programmatically when creating VMs:

```swift
try await agentService.createVM(
    vm: vm,
    db: db,
    strategy: .bestFit,  // Override default strategy
    image: image         // Optional; its architecture constrains placement
)
```

## Placement Requirements

The scheduler filters agents based on VM placement requirements — hard
constraints plus resource needs:

```swift
struct VMPlacementRequirements {
    let cpu: Int                          // Number of CPU cores
    let memory: Int64                     // Memory in bytes
    let disk: Int64                       // Disk space in bytes
    let hypervisorType: HypervisorType    // Required hypervisor backend
    let architecture: CPUArchitecture?    // Guest CPU architecture, when known
    let requiresInterVMNetworking: Bool   // Needs VM-to-VM networking (OVN)
    let siteID: UUID?                     // Site pinning (issue #343)
    let requiresSandboxRuntime: Bool      // Sandbox workload (issue #415)
    let requiresSecureBoot: Bool          // UEFI Secure Boot (issue #565)
    let requiresVTPM: Bool                // Emulated TPM 2.0 (issue #565)
    let requiresGraphicsConsole: Bool     // VNC framebuffer (issue #566)
}
```

Only agents with sufficient **available** resources that also satisfy every
hard constraint are considered eligible.

### Hard Constraints

Hard constraints are never relaxed — a VM that cannot be placed fails with a
specific error rather than landing on an agent that would silently run it
differently than requested:

- **Site pinning**: When one of the VM's networks is pinned to a site, the VM
  only places on that site's agents, regardless of capacity elsewhere. Linux
  workloads additionally require the site's OVN fabric; user-mode/SLIRP hosts
  never attach to it. Native Apple workloads retain the same-site constraint
  but use NAT without overlay guarantees. An explicit inter-VM networking
  requirement still excludes NAT-only Apple hosts. This is the first
  categorical filter in `filterEligibleAgents`.
- **Hypervisor support**: The agent must support the VM's hypervisor backend
  (from the capabilities it advertised at registration). A Firecracker VM is
  never placed on a QEMU-only agent (e.g. a macOS host).
- **Architecture match**: KVM/HVF acceleration is same-architecture only. When
  a guest architecture is specified, only agents with a matching host
  architecture are eligible; agents with unknown architecture are excluded.
  (Currently unconstrained for VM-driven placement until images carry
  architecture metadata.)
- **Network capability**: VMs requiring VM-to-VM networking are only placed on
  OVN-backed agents, never on user-mode (SLIRP) agents.
- **Sandbox runtime**: Sandboxes (OCI-image Firecracker microVMs, issue #415)
  only place on agents that explicitly advertised the sandbox runtime at
  registration (`AgentRegisterMessage.sandboxCapable` — a build carrying the
  runtime driver, Firecracker + KVM usable, and the sandbox guest base image
  on disk) **and** registered with a wire protocol that carries sandbox
  desired state (v5+). Firecracker support alone never qualifies an agent,
  and neither does the protocol version alone.
- **Sandbox networking**: a sandbox that has a NIC needs strictly more than the
  runtime (STR-103) — `AgentRegisterMessage.sandboxNetworkingCapable`, meaning
  OVN networking, the jailer barrier the NIC's namespace belongs to, and an
  installed guest image that configures the interface from its config drive.
  All three are distributed separately from the agent binary, so no version and
  no other capability implies them. Such a sandbox additionally requires
  overlay networking and, when its network is site-pinned, that site — unlike a
  VM's plain NIC, which user-mode/SLIRP satisfies with outbound NAT, a sandbox
  NIC has no user-mode form at all. Refused rather than degraded: an agent
  without the capability would boot the sandbox with no interface while the API
  keeps reporting the address IPAM allocated for it.
- **Machine profile**: A VM asking for Secure Boot or a TPM only places on an
  agent that registered with a wire protocol carrying `VMSpec.machine` (v17+),
  and a TPM additionally requires that the agent advertised
  `AgentRegisterMessage.tpmCapable` — swtpm present and usable on that host.
  The two-signal shape mirrors the sandbox runtime for the same reason: a
  version number proves the agent *understands* the field, not that the host
  can *realize* it. This constraint exists because both features fail
  silently on an agent that cannot serve them — the guest simply boots without
  Secure Boot or without a TPM, and Windows setup refuses to install with
  nothing in the API to explain why. Refusing placement surfaces the missing
  prerequisite at create time instead.
- **Graphics console**: A VM asking for a display only places on an agent that
  registered with a wire protocol carrying `ConsoleSpec.graphics` (v23+). Same
  silent-failure reasoning as the machine profile — a pre-v23 agent boots the
  guest headless while the API reports a display, and the Display tab shows
  nothing. Unlike the vTPM this is a *one*-signal constraint: candidates are
  already restricted to QEMU-capable agents, and a QEMU built `--disable-vnc`
  fails the create loudly rather than degrading, so there is no host capability
  left to advertise.

## Agent Selection Process

1. **Fetch Available Agents**: Get all online agents from AgentService
2. **Filter Eligible Agents** (staged, each stage throws its own error when it
   eliminates all candidates):
   - Agent status must be `online`
   - Agent must be in the VM's pinned site (site-pinned placements only)
   - Agent must support the VM's hypervisor type
   - Agent must advertise the sandbox runtime (sandbox placements only)
   - Agent must speak v17+ (Secure Boot or TPM placements) and advertise
     `tpmCapable` (TPM placements)
   - Agent must speak v23+ (graphics console placements)
   - Agent host architecture must match the guest architecture (when specified)
   - Agent must offer the VM's CPU type, unless that is `host` (STR-413)
   - Agent must satisfy the VM's network capability requirements
   - Available CPU ≥ VM CPU requirement
   - Available memory ≥ VM memory requirement
   - Available disk ≥ VM disk requirement
3. **Apply Strategy**: Run selected algorithm on eligible agents
4. **Return Selection**: Return agent ID or throw `SchedulerError` if no suitable agent found

### Placement Reservations

VM creation uses `selectAndReserveAgent`, and local-volume creation uses
`selectAndReserveVolumeAgent`. Both wrap selection in a
reservation step backed by the Valkey coordination layer
(`CoordinationService`, issue #258). This closes the read-decide-write race
where two concurrent creates both observe the same free capacity on an agent
and both place against it (oversubscription):

1. Before selection, each agent's reported availability is reduced by the sum
   of its **active reservations** (`resv:agent:{agentId}:*` keys) — capacity
   claimed by placements in flight that the agent's own resource reports do
   not reflect yet.
2. After selection, the VM's resources are reserved **atomically** (a Lua
   script in Valkey sums existing reservations, checks the new one fits the
   agent's reported availability, and writes it in one step). Two concurrent
   creates therefore serialize: exactly one wins the capacity.
3. If the reservation loses the race, selection re-runs with fresh reservation
   data; the now-full agent drops out in the resource filter and the create
   either lands elsewhere or fails with a clean `insufficientResources` error.

A live migration (STR-13) uses the same step for its target. Its reservation
lasts as long as the move may take, because the target reports nothing for the
VM until it arrives. The candidates are narrowed first to the agents that can
take the VM: same site, a CPU that suits the VM's type, live migration and Ceph
support.

Reservations are released when the create fails to dispatch or when the owning
agent first reports the VM or volume, at which point the agent's committed
resource report accounts for it; a ~120s TTL
is the backstop for crashes in between. If Valkey is unavailable,
reservation calls fail open — placement proceeds unreserved (the
pre-reservation behavior) rather than coupling VM creation to Valkey uptime.

## Error Handling

The scheduler throws specific errors for different failure scenarios:

### SchedulerError Types

- **`noAvailableAgents`**: No online agents in the cluster
- **`unsupportedHypervisor`**: No online agent supports the VM's hypervisor backend
- **`noUsableHypervisors`**: Online agents exist but none advertises any
  hypervisor at all (their binary probes failed at registration)
- **`architectureMismatch`**: No eligible agent has the required host architecture
- **`networkCapabilityUnsatisfied`**: No eligible agent supports the required VM-to-VM networking
- **`sandboxRuntimeUnsatisfied`**: No eligible agent advertises the sandbox runtime
- **`machineProfileUnsatisfied`**: No eligible agent is new enough (wire v17+) to realize Secure Boot or a TPM
- **`vtpmUnsatisfied`**: No eligible agent has swtpm installed to back the requested TPM 2.0
- **`graphicsConsoleUnsatisfied`**: No eligible agent is new enough (wire v23+) to realize a graphics console
- **`siteUnsatisfied`**: No eligible agent is in the site the VM's pinned network requires
- **`insufficientResources`**: Agents exist but none have enough resources
- **`invalidStrategy`**: Specified strategy name is not recognized
- **`agentServiceUnavailable`**: AgentService not properly initialized

### How placement failures surface

Placement preserves a completed result if session-lock cleanup fails after the
commit. Cleanup logs and counts the failure and discards the unhealthy database
connection; the committed placement still rings its desired-state doorbell.

Retry acceptance fences the original failed generation rather than a pre-lock
metadata generation. A metadata-only change is preserved, while a newer failed
attempt invalidates a stale request.

A failed placement retry locks and refreshes the unplaced VM before recording
its terminal result. The accepted convergence deadline identifies the attempt:
metadata edits may advance generation, while a later deadline, deletion, or
committed placement fences the old worker out of failure recording.
The placement transaction also rechecks the accepted deadline and its expiry,
including before commit, so a worker cannot provision after a terminal timeout
or take over a newer retry. Any stale reservation is released under the same
per-VM placement lock.
The operations API and UI attribute a newer failure to an older accepted target
only while that target remains unobserved; an already observed older target
retains its successful verdict.


VM create is asynchronous: the controller answers **202 Accepted** with the VM
and the generation it is converging on before placement runs, and scheduling
happens in the background dispatch. A `SchedulerError` there is wrapped so its
reason survives, and it marks the VM `degraded` — the client sees it in the
VM's `conditions`, never as a synchronous 503:

```swift
// AgentService.createVM — preserve the scheduler's reason (unsupported
// hypervisor, arch mismatch, insufficient resources, ...) instead of
// collapsing every placement failure into a generic "no agent available".
} catch let error as SchedulerError {
    app.logger.error("Scheduler failed to find suitable agent: \(error)")
    throw AgentServiceError.schedulingFailed(error.description)
}
```

## Placement State

Scheduling state is database-backed: `vm.hypervisorId` records each VM's
placement, and candidate agents are built per decision by
`AgentService.schedulableAgentsFromDatabase()`. `AgentService` holds no
cross-request in-memory placement state — consistent with the multi-replica
control plane, where the placement race is closed by the Valkey reservations
above rather than by any process-local cache.

## Monitoring and Logging

The scheduler logs detailed information about placement decisions:

```
[INFO] Scheduling VM 'web-server-1' using least_loaded strategy
[INFO] Selected agent 'hypervisor-01' for VM 'web-server-1' - CPU: 12/16, Memory: 24GB/32GB, Disk: 100GB/500GB
```

Every placement decision also runs inside a `scheduler.select_agent` span
(strategy, candidate count, selected agent, outcome), and
`Telemetry.recordPlacement` emits the same outcome and duration as metrics —
so placement failures are alertable without traces enabled.

## Future Enhancements

Potential improvements for future versions:

1. **Affinity Rules**: Place VMs together or apart based on labels/tags
2. **Failure-Domain Spreading**: Site pinning exists (a VM follows its
   site-pinned networks); spreading *across* failure domains (racks, hosts
   within a site) does not
3. **Resource Reservations**: Reserve capacity for specific projects/users
4. **Custom Constraints**: User-defined placement rules
5. **Metrics-Based Scheduling**: Use actual CPU/memory usage instead of allocations
6. **Migration Recommendations**: Suggest VM migrations to rebalance load
7. **Preemption**: Move lower-priority VMs to make room for high-priority ones
8. **GPU/Hardware Affinity**: Schedule based on specific hardware requirements

## References

- **Implementation**: `control-plane/Sources/App/Services/SchedulerService.swift`
- **Agent Integration**: `control-plane/Sources/App/Services/AgentService.swift`
- **VM Controller**: `control-plane/Sources/App/Controllers/VMController.swift`
- **Configuration**: `control-plane/Sources/App/configure.swift`
- **VM Model**: `control-plane/Sources/App/Models/vm.swift`

### Host memory accounting (STR-265, wire v66)

The agent reports `HostMemoryAccounting`: `physicalBytes`, `hostReservedBytes`,
`workloadEffectiveBytes`, and `remainingAllocatableBytes`. The last operand is
`max(0, physical - host reserve - workload effective)`; an unknown inventory
reports zero remaining bytes. `AgentResources.totalMemory` remains physical and
`availableMemory` is already net of both reservations. Placement subtracts only
coordination claims from that available value, never the host reserve again.

`WorkloadMemoryReservation` defines each workload commitment. QEMU reserves its
architecture-aligned virtio-mem region plus the host's configured QEMU allowance
(default 512 MiB). Firecracker VMs and sandboxes reserve current guest RAM plus
128 MiB. Ordinary Firecracker VMs currently launch unjailed and share the agent
cgroup; their 128 MiB is a budgeting allowance, not a newly enforced process
ceiling. Sandboxes use the same allowance as their jailer's memory ceiling.
Tenant quota continues to count guest memory.

`host_memory_reserve_mb` defaults to 1024 MiB and accepts nonnegative values.
The agent applies configuration at startup. Reserve changes affect new placement,
creates, boots, and positive growth; they do not restart, resize, or migrate
running guests. Capacity blocked by other workloads or the configured reserve
remains retryable at the same generation (STR-262). An individual footprint
larger than physical capacity remains permanent.

Manifests retain QEMU's realized **guest** reservation. Overhead is added when
accounting, so adoption and backend inventory reconciliation take the larger
per-workload reservation rather than adding the same domain twice. Provisional
claims use effective bytes and retire after the durable manifest commit. Exact
per-workload inventory absorbs any claim growth already observed by the backend,
so publication before manifest commit does not charge the same workload twice. The
control plane exports `strato_agent_memory_{physical,host_reserved,workload_effective,remaining_allocatable}_bytes`
from the agent's report; all operands also appear in memory admission refusals.
Agent and control plane must deploy matching wire-v66 builds together; v64 and v65 are
allocated to GuestConfig and host density respectively.
