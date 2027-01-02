# Sandbox suspension

A suspended sandbox has no Firecracker process and no memory on its host: only a
verified checkpoint on disk remains. This page covers when a stop suspends, how
checkpoint storage and compute are accounted, how a sandbox wakes, the agent's
journaled lifecycle, and automatic idle suspension. For the rest of the sandbox
runtime, see [sandboxes](./sandboxes.md).

::: warning
Automatic idle suspension is off by default and not validated on real VMs. It
needs a guest built with the `idle-policy-v5` feature, which no published guest
image has.
:::

## Stopping a sandbox

`POST /api/sandboxes/:id/stop` chooses between suspending and pausing:

| Body | Behavior |
| --- | --- |
| none, or no `suspend` field | Suspends when all three hold: the owning agent has reported a checkpoint estimate, its host has room to verify the checkpoint (128 MiB of memory and two copies of the checkpoint on disk, by the agent's last report), and the project's storage quota can hold it. Otherwise pauses |
| `{"suspend": true}` | Requires suspension. Returns the refusal instead of pausing: `409` without an estimate, `403` over quota |
| `{"suspend": false}` | Always pauses |

The agent reports an estimate of 0 for a sandbox whose checkpoint it couldn't load
again, because the [Firecracker version](../deployment/agents.md#sandboxes-and-firecracker)
that the sandbox runs in is gone from the host. That counts as no estimate.

The agent makes the final capacity decision. If the host filled up since its last
report, or `{"suspend": true}` skipped the check, the agent's refusal shows on
the sandbox, and the agent tries again until the stop's convergence deadline.

`POST /api/sandboxes/:id/snapshots` with `stop=true,suspend=true` first captures
the user-owned snapshot, then suspends the sandbox on the same lane.

Stopping a sandbox that has no microVM fails, because there is no memory left to
save, and it stays stopped.

## Storage and compute accounting

The control plane reserves checkpoint storage from the owning agent's estimate:
guest memory, config, and what the sparse rootfs occupies plus room for more
writes, never more than the disk's full size (`SandboxSuspensionStorage`). A
guest can write past that before it is frozen. The agent then waits and reports
a higher estimate, and the control plane adds the difference to the budget if the
quota has room for it. Otherwise the suspension runs into its deadline.

- **Compute is released late.** CPU and memory stay reserved until a settled,
  verified, VMM-destroyed report matches the current desired generation and
  admitted budget.
- **Everything else stays reserved** while suspended: the sandbox count,
  placement, uid and network identity, and checkpoint storage.
- **A wake readmits compute first.** Start, explicit restore and exec wake
  readmit compute under the shared quota locks in the transaction that writes
  running intent. Concurrent wakes cannot exceed the quota, and stale reports
  cannot undo a newer reservation.
- **The ledger is the database.** A control-plane restart or failover reads the
  same rows; no replica owns a reservation locally.

Sandbox detail exposes the retained checkpoint's evidence and the restore
duration.

## Waking

A start, an explicit restore, an exec or a
[file transfer](./sandboxes.md#file-transfer) wakes a suspended sandbox.

**Exec** on a suspended sandbox returns the `202` accepted wake mutation; no exec
session is minted during restore. Retry after convergence. The frontend and the
CLI wait at most 30 seconds and refuse superseded or degraded generations before
they request the session. When the target generation has moved, they ask the
wake's operation whether it failed or another change replaced it.

**A failed wake is not retried.** As for any failed operation, the control plane
sends an `operation.failed` webhook event and sets the desired state back to what
it observes, here suspended, at a new generation, which the agent is sent at
once. The error stays on the sandbox only until the agent has applied that
generation; the wake's operation keeps it. The agent restores the runtime's own
record in its manifest, which frees the guest memory it had reserved for the
wake, and reports the retained checkpoint's evidence for the new generation. The
sandbox is then converged as suspended again, its compute is released, and the
next start or exec tries another wake.

**A resume loads the sandbox's own checkpoint file**, so a woken sandbox no
longer shares clean memory pages with others from its template.

## Checkpoint integrity

A local checkpoint publishes `checkpoint-integrity.json` after capturing
memory and vmstate and copying rootfs and config while the guest is paused. It
binds the sandbox ID, snapshot ID, guest identity nonce, Firecracker version,
guest protocol, and the size and SHA-256 of all four artifacts.

- **Sparse files.** A version 2 manifest's digest skips the holes and zero
  blocks of a sparse file, and records what each file occupies, which is what
  the checkpoint is charged. Version 1 manifests are accepted. An agent that
  only knows version 1 refuses a version 2 manifest, so sandboxes suspended by a
  newer agent can't be woken after a downgrade.
- **Hostile files.** Files are opened relative to a pinned archive directory
  with `O_NOFOLLOW`; nonregular files and hard links are refused. Hashing uses
  bounded buffers off the runtime actor.
- **Flush order.** Artifacts are fsynced before an exclusive temporary manifest
  is fsynced and renamed; the archive and its two parent directories are fsynced
  before publication succeeds.
- **Restore in place** verifies this evidence, when present, before it drains
  streams or destroys the existing VMM. Invalid evidence cannot fall back to an
  unverified restore. An archive without the manifest restores unverified.
- **Exports** use control-plane-hashed download descriptors. The manifest is
  local evidence, not an exported artifact or a trust signature.
- **VMM teardown errors block replacement.** A missing client registry entry
  permits a retry only after the process and jail identity checks prove absence.

These checks establish local integrity and flush ordering, not restorable
machine state. They do not pin a filesystem lease across restore or prove
Firecracker, kernel or CPU compatibility. The shadow validation below is what
proves a checkpoint loads.

**Which Firecracker loads it.** A checkpoint's `vmstate` has the state format of
the Firecracker that wrote it, and another format doesn't load. A host can have
several versions side by side, so `FirecrackerInstallations` picks one for every
restore, fork and wake: the version in the manifest, or else any that can read
the state file (`firecracker --describe-snapshot`). An archive from another host
has no manifest, so there only the state file counts. If there is none, the
restore is refused before the running VMM is destroyed, as `blocked`: it goes on
once the version is installed.

## Agent lifecycle

The runtime's entry points (`SandboxRuntimeService`), all async and throwing:

```swift
noteSandboxIntent(sandboxId: String, generation: Int64, desiredRunning: Bool)
suspendSandbox(sandboxId: String, generation: Int64, automatic: Bool)
suspensionRecord(sandboxId: String) -> SandboxSuspensionRecord?
suspensionStorageEstimate(sandboxId: String) -> Int64
resumeSuspension(sandboxId: String, networkAttachments: [ResolvedNetworkAttachment])
```

Callers enter through `Agent.sandboxReconcileSuspend(_:automatic:)`, which
reserves host headroom for the validation VMM and checkpoint staging, and never
call the driver directly.

### Journal and shadow validation

The runtime journals each stage before its side effects: capturing, verified,
destroying, suspended, restoring, resuming, resumed. Internal artifacts live
under `<sandbox>/hibernation/<id>`; retiring an earlier internal checkpoint
cannot delete a user snapshot.

Before the original is destroyed, the runtime loads the checkpoint into a real
jailed *shadow* VMM through `PUT /snapshot/load` with `resume_vm: false`, checks
that it is paused, and proves its teardown.

- The shadow has its own jail and vsock filesystem, so there is never a
  duplicate guest identity channel. Its paused vCPUs never run the workload.
- A networked shadow's device is remapped to an isolated TAP in the shadow's own
  namespace, attached to nothing. This needs Firecracker's `network_overrides`
  (1.12.0 or newer).
- Shadow IDs and uid records are swept after a crash by the warm-template sweep.

### Activity during a suspension

- Pending exec handshakes are registered before their first await, and
  established user exec sessions refuse suspension. Internal log followers drain
  without counting as user activity.
- The generation and activity commit is synchronous. Activity before destruction
  aborts the capture and resumes the original. Activity or new running intent
  after destruction requests a restore.
- A wake or explicit restore binds the requested running generation before the
  first load, and rechecks it immediately before the durable `resuming` commit
  and the resume RPC. A newer stop or delete leaves the replacement paused.
  Activity recovery after committed destruction is permitted only for the
  original suspension generation.

### Restore admission

| Limit | Default | Range |
| --- | --- | --- |
| Concurrent restores per agent | 2 | 1–32 |
| Restore deadline, `sandbox_suspension_restore_timeout_seconds` | 1200 | 5–1200 |

Admission includes shadow validation. A timeout cancels and waits for side
effects to unwind; permits are held through cleanup, so an unresponsive operation
cannot race a retry. It is not a hard bound on uninterruptible kernel I/O.

A restore loads paused, commits `resuming`, then resumes and verifies the guest's
identity. A failure after that commit retains the guest and its memory
reservation instead of replaying an older checkpoint.

### Host admission

- **Disk.** A suspension reserves both the capture and the shadow's filesystem
  copies. A restore reserves the archive and the fresh jail copy, and the
  reservation survives an agent restart.
- **Memory.** The validation VMM costs a fixed 128 MiB, which is also its jail's
  `memory.max`. Guest memory and vCPUs are not reserved a second time: the VMM
  maps the memory file privately and never runs a vCPU, so guest pages are clean
  page cache that the host can reclaim. A full host can therefore still suspend
  sandboxes to free memory.
- **Manifest.** The host manifest keeps the spec and uid, releases guest CPU and
  RAM only on a verified suspended report, and keeps checkpoint storage. A
  restore persists the full reservation before it spawns. A failed reservation
  write keeps the admission claim for a retry.
- **Validation VMMs.** Each publishes its own durable RAM and disk reservation
  and restore permit before it spawns. If its destruction or the process
  inventory fails, those survive an agent restart, and cleanup releases them only
  once process death and artifact removal are proved. While that inventory is
  unknown, the agent advertises no available capacity. Recovery skips active
  validations and retries abandoned ones separately from warm-template builds.

### Recovery

Checkpoint state is local to its agent; there is no cross-host transport for it.

- If the journal or its artifacts are unavailable, or a guest was lost while it
  was being captured or resumed, recovery blocks. It never silently replays old
  memory or creates fresh state from the OCI image.
- Cold recreation is refused when a suspension journal represents the only copy,
  or a guest that may have advanced past the checkpoint.
- A sandbox that has fully resumed and then loses its microVM boots from its own
  disk, which is newer than the checkpoint. See
  [when the Firecracker process is gone](./sandboxes.md#when-the-firecracker-process-is-gone).

## Automatic idle suspension

The control plane can suspend a sandbox that is provably idle. Both switches
default off, and both must be on:

| Where | Setting | Default |
| --- | --- | --- |
| Control plane | `SANDBOX_IDLE_SUSPEND_ENABLED` | `false` |
| Agent TOML | `sandbox_idle_suspend_enabled` | `false` |
| Agent TOML | `sandbox_idle_seconds` (positive) | 300 |
| Agent TOML | `sandbox_minimum_residency_seconds` (positive) | 60 |
| Agent TOML | `sandbox_idle_excluded_sandbox_ids` (UUID array; an invalid entry refuses the configuration) | empty |

Enabling the agent setting alone cannot bypass the control-plane switch, the
negotiated guest version or missing evidence.

### Which guests are eligible

Only a running sandbox with no NIC whose guest negotiated control protocol 5 in
its handshake. Published guest images use version 6, which has no idle policy; a
build with the `idle-policy-v5` Cargo feature advertises version 5 only if its
cgroup monitor works. Manual suspension has no such requirement.

Within such a guest, the workload's processes must be non-root and fully
contained in the monitored cgroup. CPU and I/O counters, runnable tasks, sockets
and active or anonymous execs count as activity. Networked, root or privileged,
unaccounted, unreadable and incomplete workloads are *unknown*, never idle.

### Evidence

Idle is proved, never assumed. Seeing no API calls or no telemetry is not proof.

- Eligibility requires fresh, authoritative evidence of zero active sessions and
  pending commands, no snapshot or restore work, full-snapshot backend support,
  and known guest and network activity. Missing counters, stale evidence, and
  invalid or future timestamps deny it.
- The runtime combines pending handshakes, established exec sessions, explicit
  user-stream observations, and guest and network coverage. An absent
  user-stream count, queued control-plane command count, or guest or network
  proof is unknown, never zero. Runtime handshakes alone do not prove that no
  command is waiting on the control plane.
- Host sampling uses a monotonic idle and residency window; a guest cannot
  backdate the first host observation. Freshness is the control plane's receipt
  time, not the guest's clock.
- Replay, agent restart, reconnect, source changes and unknown samples reset
  eligibility. Snapshot, restore, boot and stop requests invalidate idle proofs.
  A new runtime uses a new activity incarnation, and a persisted timestamp alone
  cannot authorize suspension.
- Minimum residency starts again after a restore. It does not reset the
  independent [idle TTL](./sandboxes.md#quotas-ttl-and-expiry) clock, and
  automatic suspension does not reset idle TTL either.

### Nomination and admission

Activity reports are ordered and bound to the guest's identity. They only
nominate. The control plane then:

1. Takes the sandbox row lock and admits checkpoint quota.
2. Records system intent through `ResourceMutation`, as a desired `Suspended`
   generation marked automatic.
3. Issues a durable, expiring token bound to the generation, activity revision,
   placement and the agent's current inventory session.

A user admission invalidates the token. Metadata, log and snapshot activity
cancels automatic intent through a quota-admitted wake. Explicit stop and
deletion keep their meanings.

On the agent, `prepareIdleSuspension(sandboxId:policy:)` only prepares
eligibility and never calls the suspend driver. Automatic suspension requires
that claim at entry and rechecks it immediately before the destruction commit. A
changed activity epoch, fresh user stream, unknown coverage, concurrent snapshot,
expired observation or changed residency cancels the capture and recovers the
original guest. Repeated quiet observations refresh freshness without
invalidating the activity epoch. A runtime without support answers with an
explicit unsupported-backend verdict.

### The guest fence

Between nomination and destruction, the guest itself is fenced so that no command
can start unnoticed. Policy enters through
`Agent.sandboxReconcileSuspend(_:automatic:fence:)` with `automatic: true`, the
admitted desired generation and a matching `SandboxAutomaticSuspensionFence`
(`operationId`, `generation`, `activityRevision`, `admissionToken`,
`guestProtocolVersion`). The journal envelope binds the sandbox and checkpoint
IDs and the guest identity nonce.

The fence transport has four operations, each with a 20-second budget where it
talks to the guest or the control plane:

| Operation | Effect |
| --- | --- |
| `prepare(context) -> UUID` | The guest atomically closes command admission and freezes the workload cgroup, while PID 1 keeps answering |
| `query(context)` | Returns `absent`, `prepared(token)` or `released` |
| `validateAdmission(context)` | Asks the control plane whether its token still holds. The VMM is paused at this point and cannot answer |
| `release(context)` | Thaws the guest and reopens admission |

Guest operations are idempotent by operation ID, keep that state through
checkpoint and restore, and never reuse a released operation. A release that
arrives before its prepare leaves a cancellation tombstone.

The order, with what is durable at each step:

1. Persist prepare-pending, then prepare. A lost reply is recovered by querying
   the same operation, without a second freeze.
2. Journal the prepared token, then capture and shadow-verify.
3. Validate admission against the control plane's token. A sampled activity
   revision is not enough: admissions invalidate the token and request a wake.
4. Recheck host generation and activity synchronously, then commit destruction.

Recovery rules:

- An interrupted capture, or a resumed journal with a closed fence, reports
  Starting even when its VMM is Running, so the planner keeps recovering the
  original guest.
- Rollback verifies the surviving original's identity and releases the fence
  before it deletes the candidate journal.
- A verified restore releases the fence before it commits `resumed` or admits
  exec. Restoring an older checkpoint repeats the release even if an earlier
  copy of the guest acknowledged it.
- Release-pending is durable before its RPC, and the journal stays blocked until
  a query confirms `released`. A restart retries the same operation, even when
  the host never received its prepare token.
- A failed release keeps the recovery evidence and blocks exec. An unknown thaw
  keeps admission closed. A missing guest or adapter never implies a successful
  thaw and never authorizes cold recreation.
- When an adopted guest is found paused, the agent learns its actual protocol
  version from an identity-verified ping before it releases the fence.

## Validation

Fixture suites prove ordering and recovery contracts. Real capture and load, the
host memory floor, process continuity, agent-restart behavior and restore latency
under load are measured by `deploy/compose/sandbox-suspend-test.py` on a
Firecracker agent host; see
[sandbox suspension in the E2E runbook](../development/e2e-testing.md#sandbox-suspension).

The floor for a suspended sandbox is no Firecracker process and no cgroup memory
on the host; only the checkpoint's bytes on disk remain. As a reference point
from a run on Firecracker 1.16.1, a 512 MiB sandbox's checkpoint took about 1 GiB
of disk and restored in about 0.8 s in the agent.
