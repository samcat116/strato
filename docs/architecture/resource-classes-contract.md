# Workload resource classes

A resource class decides how much of a host a VM or sandbox reserves and how the host limits it at
run time. Every site has two classes: **guaranteed**, the default, reserves resources 1:1;
**burstable** shares CPU, and optionally memory, between mostly idle workloads. This page covers
the class fields, assignment, placement and admission rules, and the accounting behind them.
[Burstable runtime enforcement](./burstable-runtime.md) covers how hosts apply the limits.

## The two classes

| | Guaranteed | Burstable |
| --- | --- | --- |
| Class ID | `00000000-0000-0000-0000-000000000001` | `00000000-0000-0000-0000-000000000002` |
| Configurable | No | Yes, per site |
| Default policy | Both ratios 1, weight 100, memory-high 100 | CPU ratio 4, memory ratio 1, weight 100, memory-high 99 |
| Backends | All | QEMU VMs and sandboxes, on hosts that report complete enforcement |

A class is identified by the pair (site ID, class ID); the class IDs are the same in every site.
A workload with no class reference is guaranteed. An unknown, corrupt, or cross-site reference is
refused; it never falls back to guaranteed.

## Policy fields

A workload carries a snapshot of the class it was admitted under, on `VMSpec.resourceClass` or
`SandboxSpec.resourceClass`. Creation, desired state, the agent's manifest, restart, and adoption
all read that one snapshot.

| Field | Type | Meaning |
| --- | --- | --- |
| `classID` | UUID | Class identity within the site |
| `siteID` | UUID | Placement must match this site |
| `revision` | integer > 0 | Policy revision the workload was admitted under; guaranteed is always 1 |
| `kind` | `guaranteed` / `burstable` | Unknown values fail decoding |
| `cpuAllocationRatio` | 1–64 | vCPUs per physical CPU reserved |
| `memoryAllocationRatio` | 1–16 | Guest memory per byte of physical memory reserved |
| `cpuWeight` | 1–10000 | cgroup v2 fair share. There is never a CPU quota or pinning |
| `memoryHighPercent` | 100 for guaranteed, 1–99 for burstable | Share of the guest grant above which the host throttles |
| `hardLimitPolicy` | `guestAndBackend` | The hard limit is the guest grant plus backend overhead |
| `maxCPUPressure10` | 0–100, default 10 | Host CPU pressure (PSI `some avg10`, percent) above which burstable admission stops |
| `maxMemoryPressure10` | 0–100, default 5 | Same, for memory pressure |
| `maxTelemetryAgeSeconds` | 15–300, default 60 | Oldest pressure sample admission accepts |

Missing or out-of-range fields fail decoding. The ranges are limits on what can be configured,
not recommendations for safe overcommit.

## Using burstable

Burstable suits workloads that are mostly idle. By default it shares CPU only: four vCPUs take one
physical CPU of a host's capacity, while memory is reserved in full.

- **CPU under contention follows the weight, not the vCPU count.** Every workload, guaranteed ones
  included, has weight 100 unless its class says otherwise. On a busy host, a 1-vCPU burstable VM
  and an 8-vCPU guaranteed VM therefore get the same share. Give burstable a lower `cpuWeight`
  where guaranteed workloads must come first. Unused CPU is always free to take.
- **Raising `memoryAllocationRatio` above 1 shares memory too.** Lower `memoryHighPercent` with it,
  for example to 80, so that a host slows down workloads that near their grant before it runs
  short.
- **Leave `memoryHighPercent` at 99 while memory is reserved 1:1.** Above the threshold the kernel
  delays every new page. On a host without swap it cannot reclaim guest memory, so the guest nearly
  stops. Linux guests fill free memory with file cache, so most reach the threshold sooner or
  later, and the stalls also raise the host's memory pressure, which makes the host refuse more
  burstable work.
- **A pressured host refuses new burstable work and growth**, and says which limit it is over.
  Guaranteed placement is unaffected, and nothing already running is moved or stopped.

## Configure and assign

| Task | How |
| --- | --- |
| Show a site's classes | `strato resource-class list --site <UUID>`, or `resourceClasses` on `GET` site |
| Change the burstable policy | `strato resource-class configure --site <UUID>` with `--cpu-ratio`, `--memory-ratio`, `--cpu-weight`, `--memory-high-percent`, `--max-cpu-pressure10`, `--max-memory-pressure10`, `--max-telemetry-age-seconds`; or `burstableResourcePolicy` on `PUT` site |
| Assign a class at creation | `resourceClass: { siteID, classID }` in the VM or sandbox create request; `--resource-class-site` and `--resource-class-id` together on the CLI. Omit both for guaranteed |
| See which backends a site can run burstable on | `burstableBackends` on the site (`qemuVM`, `jailedFirecrackerSandbox`) |

The class catalog uses the existing site permissions. A class reference is checked against the
project's root organization, and the caller needs `site:read` on the site. The UI offers both
classes per site and disables burstable where no online host can enforce it. VM and sandbox detail
views show the admitted class revision and what the workload reserves on its host.

Editing the burstable policy increments its revision and applies to new placement and growth only.
Existing workloads keep the snapshot, limits, generation, and reservation they were admitted with;
an edit never restarts, migrates, or reprices them.

## Where burstable is refused

| Check | When | Result |
| --- | --- | --- |
| Hypervisor cannot enforce limits (ordinary Firecracker VMs, Apple VMs) | API assignment | `422` |
| Host does not report complete enforcement for the backend | Placement, VM growth, agent realization | Refused with the reason |
| Host pressure is above the class limits, or its pressure sample is missing or stale | Placement, VM growth | Refused with the reason |
| Class belongs to another site than the host | Placement | Refused |

A host supports burstable for a backend when it reports exactly one enforcement record for that
backend with all four facts true (see [host support](./burstable-runtime.md#host-support)).
Pressure freshness is judged by when the control plane received the sample, not by the agent's
clock; repeated identical samples keep their first receipt time.

Only new placement and positive growth are gated. Unchanged grants and deletes are never refused,
and guaranteed workloads keep their normal capacity checks.

## Reservation arithmetic

| Quantity | Formula |
| --- | --- |
| Physical CPU | `vCPUs / cpuAllocationRatio`, stored as micro-units (1 CPU = 1,000,000), rounded up per admission |
| Physical memory | `ceil(guest commitment / memoryAllocationRatio) + backend overhead` |

- CPU keeps its fraction: four 1-vCPU workloads at 4:1 reserve one physical CPU. Host inventory and
  coordination claims use the same micro-units.
- Backend overhead is never discounted by the ratio.
- For QEMU, the guest commitment is the architecture-aligned memory-hotplug commitment, which can
  exceed the current grant. Runtime limits use the current grant instead.
- Arithmetic saturates toward a full host, never toward more free capacity.
- A host's reported allocatable memory is already net of the host reserve and of the workloads in
  its inventory. Placement subtracts only outstanding claims from it.

Each workload persists its `admittedReservation`: `grantedCPUs`, `guestCommitmentBytes`,
`cpuMicroUnits`, `discountedGuestBytes`, and `backendOverheadBytes`. Workloads without one are
accounted at 1:1. Growth keeps the existing reservation and prices only the increase at the
current revision, so a workload can hold commitments from more than one revision.

## Runtime limits

For a burstable workload with current guest grant `G`, backend overhead `O`, and
`memoryHighPercent` `P`:

```
memory.max  = G + O
memory.high = floor(G * P / 100) + O
cpu.weight  = cpuWeight
```

The limits are then aligned to the host's base page size `S`, because the kernel counts memory
limits in pages: `memory.high` rounds down to a multiple of `S` and `memory.max` rounds up. For
example, 9900/10000 bytes becomes 8192/12288 with `S` = 4096. The agent refuses limits that
overflow, a nonpositive grant, or a result where `0 < memory.high < memory.max` does not hold.

The percentage applies to the current guest grant only. Maximum memory, balloon targets, placement
ratios, the host reserve, and host physical memory do not enter the limits. Guaranteed workloads
do not get these limits.

## Placement and growth transactions

- **Placement** holds the workload row lock and a shared lock on the site's class catalog while it
  selects a host and persists the owner, the class snapshot, and the admitted reservation.
  Repeating a committed placement keeps its owner and pricing.
- **Growth** plans from the freshly locked row. Sizing, snapshot, reservation, quota, and desired
  generation commit in one transaction, serialized on the agent row. A burstable workload that has
  no admitted reservation cannot grow, because its original pricing is unknown.
- **Growth claims** are keyed `<workload UUID>:growth:<generation>:<mutation UUID>`, so a retry
  replaces its own claim and a rollback removes only the claim it created. The claim covers the
  positive increase over the persisted reservation.

Pending growth is also stored in PostgreSQL (`agent_resource_admissions`) and subtracted from the
host's last accepted capacity report. These charges have no expiry: a Valkey restart, a
control-plane outage, or an uncertain commit never frees them. While both the durable charge and a
coordination key exist, capacity is counted twice, which is the safe direction.

## Enforcement acknowledgement

A host's readiness says what it can do. Each observed-state report also says what was applied, in
`ObservedStateReport.resourceEnforcement`:

| Field | Meaning |
| --- | --- |
| `agentBootID`, `sequence` | Identify the agent process and order its reports. Sequences must strictly increase |
| `sampledAt` | Agent time, for diagnostics only |
| `inventoryComplete` | Whether the report accounts for every workload on the host |
| `acknowledgements` | One record per burstable workload whose limits were applied and read back |

Each acknowledgement carries `kind`, `workloadId`, `appliedGeneration`, the `resourceClass`
snapshot, `backend`, `accountedReservation`, `runtimeGuestBytes`, `pageSizeBytes`, `desiredLimits`,
`appliedLimits`, `cpuQuotaUnlimited`, and `ownershipVerified`.

The agent acknowledges a workload only when it is running at that generation with no convergence in
progress and no failure, its guest grant and limits were read back from its own cgroup, and the
same report's capacity figures account for its reservation exactly once.

The control plane accepts a report only from the agent's current connection, and only with a
higher sequence than the last one. A new boot ID is accepted only on a new connection. Then:

- Incomplete or inconsistent accounting sets the host's placement capacity to zero until a valid
  report arrives.
- An acknowledgement releases a pending growth charge only when it matches the workload's owner,
  site, backend, class snapshot, committed generation, reservation, guest grant, and page-aligned
  limits, with verified ownership and no CPU quota.
- A newer generation releases earlier charges only when the stored chain of reservations from each
  charge to the acknowledged one is unbroken.
- Missing, failed, or mismatched evidence keeps the charge. A deleted or moved workload's charges
  are released when a complete inventory no longer lists it.
- After an agent restart or a new agent connection, placement on that host waits for a
  fresh valid report. Pending charges survive.

The control plane saves the accepted capacity and removes the covered charges in one transaction,
and releases the matching coordination keys after it commits.
