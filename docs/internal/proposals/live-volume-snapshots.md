# Live volume snapshots and crash recovery

Proposal for [#2163](https://github.com/samcat116/strato/issues/2163).
**Production disabled pending lab evidence.** A Linux agent built with
`swift build --package-path agent -Xswiftc -DSTRATO_LAB_LIVE_BACKUP` for a
disposable lab can negotiate `storage/live-volume-backup-v1` for QEMU.
Standard builds and simulations cannot. Upgrade all control-plane replicas
and apply migrations before registering a lab agent. Do not downgrade while
an operation is outstanding or allow other libvirt job managers on the host.

POST /api/volumes/:id/snapshot with
`{"name":"live-test","consistency":"crashConsistent"}` on a settled running
guest with a writable attached local disk. The same request without consistency
must return 409. Poll the volume snapshots list for convergence and verify
`consistency` appears only after capture. Unknown consistency requests must
fail. Existing Ceph capture stays crash-consistent. Quiescence is unsupported.

The lab implementation takes one push at a time per agent. A partial unique
index retains the per-VM owner until the agent reports a storage path or confirms
deletion. The agent writes `volume-backup.json` alongside its VM manifest.
The job binds snapshot, VM, volume, live domain ID, size and a random staging
attempt. A confirmed begin or exact active XML match authorizes monitoring.
An idle domain alone never permits publication. A durable completion receipt
allows replay of publication and inventory after restart. On cancellation let
the writer finish, then discard the attempt. Never abort a domain job by name.
An unresolved submission, changed domain or unreadable journal can keep the
host backup slot fenced. Inspect the daemon and journal on a disposable host
before recovery. Do not clear the journal to force another attempt.

## Ownership shared with migration and resize

[Migration #2388](https://github.com/samcat116/strato/pull/2388) checks pending
snapshots and restores under lock. [Growth #2390](https://github.com/samcat116/strato/pull/2390)
rechecks the migration journal, domain job and selected disk job. A pending
snapshot row can disappear on cancellation, and a job query is only an observation.
Neither authorizes a new writer or a domain-wide abort.

Today the capture planner takes the snapshot and parent volume lanes, plus the
VM lane when the holder is known. The migration journal excludes both the parent
disk and named holder at planning and again before storage capture. Current Ceph
desired entries omit the holder to preserve behavior on older agents. The final
check and backend call are separate. The lab requires Strato to be the sole disk job manager.

Before production rollout, extend these guards to every participant in this order.

1. In the admission transaction use the existing volume-before-VM lock order
   from VMMigration.lockVolumes. Lock affected volume rows in UUID order, then the
   VM, reload placement, generations and the complete attachment set, and retry
   on drift. Keep VMMigrationFreeze.requireSettled, quota and idempotency checks.
   Check existing migration, restore, checkpoint and unconverged device work
   reciprocally, including drain and deletion paths outside ResourceMutation.
2. Persist one exclusive claim per VM and each affected volume in that transaction
   with a unique resource key. Bind all rows to the existing operation ID, kind,
   monotonically increasing VM epoch, requested generation, agent and placement,
   expected disk identities and prior sizes. Never reuse epochs after release.
   A snapshot claims one disk and the whole VM because freeze is guest-wide.
   Migration claims all disks. Resize, checkpoint, attach, detach, restore and
   power or placement changes must also contend for the VM. Refuse conflicting
   requests with 409. Replaying the same operation returns its original claim.
3. Send the claim through versioned desired state only to capable agents. In the
   existing serial lanes re-read the live migration journal, verify the assignment,
   domain UUID and incarnation, actual holder, disk serial, source and format.
   Persist the epoch and intent under the same host arbiter used by migration
   and growth **before** any RPC. Reject stale work against a durable high-water
   mark. Probe domain and all participating block jobs. Busy, unknown, unsupported,
   unreadable journal or partial inventory means wait. A check followed by an
   unlocked RPC still races. Route every Strato writer through the arbiter and
   require exclusive management of guest quiescence and disk jobs.
4. Retain ownership across missed heartbeats, agent restart, cancellation, deletion
   intent and control-plane timeout. A timeout triggers recovery, never takeover.
   Persist terminal evidence before compare-and-delete of the exact claim in the
   control plane. Keep migration's arrival precedence and both host journals.
   Lost hosts require confirmed fencing before reassignment. An old callback
   cannot release a newer epoch. Valkey, a lane and an expiring lease are not
   substitutes for this record.

Migration must distinguish its own outgoing job from backup or unknown state.
Do not call domainAbortJob based on nonzero job type, elapsed time or a journal
entry alone. If libvirt cannot bind cancellation to the owned job without a race,
let the job finish under the fence and discard the result on cancellation.
For resize, remeasure actual backing and live capacity after an ambiguous reply.
Never issue a smaller resize to undo a grow.

## Two independent thaw paths

A host-only timer cannot guarantee thaw when the guest agent hangs. A timed-out
freeze can run after an early thaw. The standard [QGA freeze and thaw commands](https://www.qemu.org/docs/master/interop/qemu-ga-ref.html#command-guest-fsfreeze-freeze)
do not carry a Strato epoch or expiry. A positive count alone also cannot prove
that the selected disk's filesystems participated. Require a verified guest
interlock before admitting quiesced capture. Stock QGA alone remains ineligible.

- On the host, a separately supervised service owns the quiescence RPCs and a
  second independent connection for recovery. It must survive stopping the
  Strato agent and its entire service cgroup. Persist a root-only, versioned
  intent using DurableFileWriter before arming. Include host boot ID, domain
  UUID and incarnation, guest boot ID, claim, snapshot ID, staging identity,
  phase and absolute monotonic deadline. Arm a non-renewable timer and acknowledge
  readiness only after the journal and timer exist. No agent code may issue a
  late freeze directly. On lost client, cancellation, error, or deadline, close
  the guest epoch immediately. Retry via an independent channel with bounded
  RPCs. On supervisor restart scan before accepting work. Recover immediately
  on boot change or ambiguous time. Do not target a replacement guest by name.
- In the guest, require an authenticated, epoch-aware integration with the
  freeze execution path. Arm a separately supervised local rescue process
  before the first freeze, with pre-opened mount handles and all resources
  needed to thaw without disk writes or the QGA event loop. Serialize arm,
  freeze and close per guest boot. Close must invalidate the epoch even when
  it overtakes arm. Reject delayed, repeated or expired freezes. Persist the
  high-water mark before acknowledging arm and never rearm an old epoch on
  restart. Keep a closed receipt available for idempotent recovery. A guest
  reboot changes the boot identity. Reject requests for the prior boot.
- The rescue process must be able to thaw partially frozen mounts even with
  the foreground worker blocked. Expiry revokes new work and starts rescue.
  Keep checking for late completion until all in-flight freeze calls have
  drained and every owned mount is confirmed thawed. A hook that returns
  before an unbounded QGA freeze, or a timer waiting on the same blocked lock,
  cannot satisfy this contract. If this cannot be implemented with the deployed
  guest integration, keep quiesced mode unavailable. Do not thaw an unrelated
  pre-existing freeze.
- Proposed lab budgets are 5 seconds to host rescue and 10 seconds to guest
  rescue from each local arm, using suspend-aware monotonic clocks. Never
  extend either on retry. Require both positive arm receipts before freeze,
  a fresh remaining budget before begin and proof that neither rescue fired
  during the point-in-time operation. Test actual time to restored write
  progress. A stopped guest CPU, hung kernel or inaccessible guest cannot be
  given a hard wall-clock guarantee. Alert, retain the fence and prohibit
  publication on unknown thaw. No automatic reboot or force unlock.

## Capture and recovery

Persist each intent before sending the operation. Record replies against the
exact epoch. On restart never issue freeze or begin again for uncertain work.

| Durable state | Required action after failure or restart |
| --- | --- |
| Claimed, no arm sent | Prove no work issued and retire the claim |
| Arm or freeze possible, including lost reply | Close that epoch, verify all owned mounts thawed and reject the capture |
| Begin possible, job unknown | Close immediately, reconcile only the matching job and staging identity, hold on ambiguity |
| Point acknowledged, thaw pending | Close immediately, require a matching receipt and uninterrupted freeze evidence |
| Thawed, copy still running | Keep disk and VM claims, wait for positive terminal evidence |
| Completed, inventory missing | Verify durable manifest, identity and artifact, replay the original capture without copying again |
| Failed or cancelled | Confirm thaw and terminal job state before removing owned staging and releasing claims |

For local volumes use a full [libvirt push backup](https://libvirt.org/formatbackup.html)
to a new private qcow2 staging file. Explicitly exclude every other disk. Match
the active XML to the expected target. For Ceph use the deterministic RBD
snapshot on the verified image. Thaw immediately after backup begin or RBD
snapshot creation, including error paths. Never wait for the local transfer
before thaw. No live file conversion, incremental chain or changed-block tracking.

Publish only after positive completion and thaw evidence. A missing job, a valid
header or an existing RBD name cannot prove success. Persist a manifest binding
the snapshot, generation, disk, epoch, point evidence, consistency and terminal
result before atomic local publication and SnapshotRecord inventory commit.
Reconcile crashes between those steps by identity. Quarantine orphaned or
contradictory artifacts. Never use them for restore or export. Require matching
freeze/thaw counts, covered mounts and an uninterrupted receipt to report
filesystem consistency. Legacy facts stay unknown. Keep capture single-volume.
No application or cross-volume consistency is implied.

The lab path always skips freeze and explicitly requests crash consistency.
For a future quiesced request refuse missing QGA by default. Never downgrade
a timeout, partial freeze or failed thaw. Version the protocol, capability,
OpenAPI, generated clients and observed facts together before changing admission.

## Evidence required before activation

Run `python3 scripts/tests/test_snapshot_watchdog.py -v` for the executable
state model. It assumes the guest interlock and independent clocks work. It
does not exercise libvirt, a real timer, persistence or the API.

On disposable hosts use POST /api/volumes/:id/snapshot and the matching restore
endpoint. Record operation IDs, event ordering, actual freeze durations, writer
progress and restored bytes for each case.

1. Keep local raw, local qcow2 and Ceph disks under ordered checksummed writes.
   Include a sibling disk and validate the selected point, independence after
   later writes, clean offline filesystem checks without replay and AppArmor
   access to staging. Repeat with a detached source and a legacy agent.
2. Stop the agent cgroup at every boundary above. Separately kill the host
   supervisor, disconnect libvirt, wedge QGA, restart the guest helper, lose
   replies and delay freeze until after close. Verify bounded write resumption
   without restarting Strato. Check stale timers against a new guest incarnation.
3. Cancel before arm, during freeze, begin, transfer and publication. Inject
   partial freeze, mismatch, ENOSPC, RBD timeout, journal failure and missed job
   completion. Verify no failed artifact becomes restorable and no retry moves
   the point. Verify explicit absence and unknown-agent behavior separately.
4. Race migration and drain, grow, checkpoint, attach, detach and a second
   capture in both admission orders. Restart both control plane and agent
   while ownership is held. Include unknown and foreign jobs. Require exactly
   one owner, no unrelated abort, no premature release and successful re-drive
   only after the prior operation is settled.

### Guest shutdown during push

In the disposable lab, shut the guest down during a push, restart the agent,
then request snapshot deletion. Verify the same persistent domain UUID is
inactive (ID -1) and shut off. Only then may deletion discard the attempt and
release the journal without the original running ID. Verify the snapshot row
is finally reaped and VM start becomes available. Repeat with paused, missing,
unreadable and replacement domains. None of these permits stopped-writer
cleanup. Never publish bytes on this recovery path.
