# Burstable runtime enforcement

How an agent applies and verifies the cgroup v2 limits of a burstable VM or sandbox: which hosts
qualify, where the limits live, the order of operations in each lifecycle step, and what the agent
reports back. [Workload resource classes](./resource-classes-contract.md) defines the classes, the
limit formulas, and the control-plane side.

Guaranteed workloads, and workloads without a class, do not take any of these paths.

## Limits

The agent computes limits from the class snapshot the workload was admitted with and its current
guest grant, then aligns them to the host's page size
([formulas](./resource-classes-contract.md#runtime-limits)):

| Control | Value |
| --- | --- |
| `memory.high` | Guest grant × `memoryHighPercent`, plus the backend allowance, rounded down to a page |
| `memory.max` | Guest grant plus the backend allowance, rounded up to a page |
| `cpu.weight` | The class's `cpuWeight` |
| `cpu.max` | Always unlimited. A burstable workload never gets a CPU quota |

The page size is read from the enforcing host, never assumed to be 4096. The kernel counts
[memory limits in pages](https://docs.kernel.org/admin-guide/cgroup-v2.html#memory-interface-files),
so libvirt's KiB arguments and the jailer's byte arguments both express the same page-aligned
targets. A threshold too small to represent is refused.

For a QEMU VM the backend allowance is the one the VM was admitted with, not the host's current
`qemu_memory_overhead_mb`. Limits, host accounting, and the control plane's reservation therefore
stay equal when that setting changes or the VM moves to a host with another setting. The VM takes
on a larger allowance the next time it grows.

## Host support

At every registration the agent decides, per backend, what the host can prove. It advertises four
facts as `resourceClassEnforcement`, applies the same record to its own runtimes, and logs the
reason when burstable is unavailable. All four must hold.

| Fact | QEMU through libvirt | Jailed sandbox |
| --- | --- | --- |
| `controllersDelegated` | `cpu` and `memory` are in the root `cgroup.controllers` | Same |
| `stableOwnership` | systemd runs the host and `systemd-machined` is installed | New sandboxes use the jailer, and nothing blocks it |
| `preExecutionEnforcement` | libvirt is usable | Same as ownership |
| `effectiveReadback` | PID 1 is in `/init.scope`, so the agent sees the host's own hierarchy | The host uses the unified hierarchy |

Only `cgroup.controllers` counts. An idle host leaves `cpu` out of the root
`cgroup.subtree_control` until something asks for it, and libvirt and the jailer both do.

Ordinary Firecracker VMs run without the jailer and have no cgroup of their own, so they cannot be
burstable.

On a host without complete support, the agent refuses burstable create, adopt, resize, boot, and
restore with a retryable blocked-convergence error, before it does any backend or storage work.
Delete is never gated.

## Where the limits live

The jailer puts everything in one cgroup, `/sys/fs/cgroup/firecracker/<id>`. libvirt on a systemd
host splits a VM's limits over two:

```
machine.slice/machine-qemu\x2d<domain id>\x2d<name>.scope   cpu.weight, cpu.max
└── libvirt                                                  memory.high, memory.max, process list
    ├── emulator                                             threaded; cgroup.procs can't be read
    └── vcpu0 …
```

The scope name contains libvirt's domain id, which changes at every start, so the agent asks
libvirt for the domain on each readback instead of storing a path. systemd may write the weight
shortly after libvirt has answered, so a weight mismatch gets a two-second grace before it counts.

libvirt maps `memtune` soft and hard limits to `memory.high` and `memory.max`, and `cputune` shares
to `cpu.weight` ([CPU tuning](https://libvirt.org/formatdomain.html#cpu-tuning)). The agent sets
these through libvirt and never writes a QEMU VM's cgroup files itself. When it rewrites domain
XML it refuses duplicate tuning elements and any existing CPU quota.

## Lifecycle

| Step | What the agent does | On failure |
| --- | --- | --- |
| Create | Checks host support, then defines the libvirt limits or passes them to the jailer before the guest runs | Refuses before spawning anything |
| Boot, restart | QEMU: writes the limits into the persistent domain immediately before boot. Sandbox: respawns under the jailer with the persisted limits | Boot is blocked at the same generation. The agent never falls back to no limits |
| Adoption | Checks that the running process is the workload it owns, puts the admitted limits back if it finds others, and reads them back | Keeps the workload running, reports no enforcement, and takes no new burstable work |
| Memory growth | Raises `memory.max`, then `memory.high`, verifies, then grows the guest | The previous limits stay in force; the failure is reported against the current generation |
| Memory shrink | Shrinks the guest, then lowers the limits | Limits are never lowered under the old grant |
| Delete | Stops the process, then removes its own cgroup | Never touches a parent or another workload's cgroup |
| Class edit | Nothing. A workload keeps its admitted snapshot | — |

Per backend:

- **QEMU.** The persistent domain XML stores the admitted snapshot and the last acknowledged guest
  grant. Boot and checkpoint restore start the domain paused, verify the limits, then resume. A
  per-domain guard prevents overlapping limit changes. Ownership is established from libvirt's
  answer for the current run (domain UUID, PID file, unchanged process), never from a guessed
  scope name or a search of descendant cgroups.
- **Sandboxes.** The jailer creates the cgroup and sets its limits before it starts Firecracker.
  The agent validates a new process before it configures the machine or loads a snapshot; on
  failure it destroys only that new process. A burstable restore loads paused, checks the restored
  vCPUs and memory against the grant, verifies the limits again, then resumes.

## Readback and acknowledgement

The agent reads limits back only from the cgroup its backend owns. It rejects the hierarchy root
and non-canonical paths, and requires finite page-aligned memory limits, the class weight, and an
unlimited `cpu.max`. A missing or malformed value never counts as applied.

After a workload converges, the agent records the generation, snapshot, reservation, and grant it
applied. Those records live in memory only: after an agent restart, a workload is acknowledged
again only once it has been adopted and read back.

Each observed-state report carries a boot UUID, an increasing sequence number, and one
acknowledgement per burstable workload that is running at its recorded generation with verified
limits. The capacity figures in the same report come from the same snapshot of the host, so each
acknowledged reservation is counted exactly once. If a workload changes while the agent is
sampling, or the agent cannot account for everything on the host, the report omits the
acknowledgement or marks the inventory incomplete with zero allocatable capacity.

The control plane decides what an acknowledgement releases; see
[enforcement acknowledgement](./resource-classes-contract.md#enforcement-acknowledgement). The
agent never releases capacity claims.

## Verification

| Tool | What it covers | Needs |
| --- | --- | --- |
| `scripts/tests/check-burstable-cgroup.py` | Read-only comparison of one cgroup's limits with expected values; captures memory events, PSI, and CPU statistics | The cgroup path (for QEMU, the machine scope) |
| `BurstableLibvirtTests` | QEMU on a real kernel: create, boot, live growth, adoption by a restarted agent, a changed overhead setting, a new start, delete | Root, libvirtd, `STRATO_LIBVIRT_BURSTABLE_KERNEL` |
| `BurstableSandboxTests` | Sandboxes on a real kernel: cold and warm starts, filling memory, checkpoint, fork, restore in place, stop and start, adoption by a restarted agent | Root, KVM, Firecracker 1.16.2 or newer, `STRATO_BURSTABLE_SANDBOX_KIT` |

Both kernel suites are opt-in and do not run in CI. The remaining burstable tests use process and
file fixtures and do not exercise kernel behavior.

Measured on libvirt 12.0.0 and Ubuntu 26.04: weights of 100, 100, 100, and 50 on one CPU gave 32%,
33%, 35%, and 17%; a lone weight-50 guest got the whole CPU; and crossing `memory.max` killed only
that guest's QEMU process.
