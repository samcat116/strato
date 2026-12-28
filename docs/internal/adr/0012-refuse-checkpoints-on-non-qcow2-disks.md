# ADR 0012: Refuse full-VM checkpoints on non-qcow2 disks until vmstate has its own home

- **Status**: Accepted
- **Date**: 2026-12-17
- **Deciders**: Sam Schmitt
- **Scope**: STR-161 (issue #943), full-VM checkpoints on Ceph RBD and other raw volumes
- **Affects**: `POST /api/vms/{vmID}/snapshots`, the agent's checkpoint capture, ADR 0002's path to Ceph as a default pool

## Context

A full-VM checkpoint (`storage.md`, "Full-VM checkpoints") is a libvirt system
checkpoint. Guest RAM and device state go into an **internal** snapshot inside
the VM's own qcow2 disks, tagged `strato-<snapshotId>`. That is why there is no
separate state file to track, why delete is idempotent, and why a create whose
reply was lost can be confirmed by asking libvirt whether the tag exists.

Ceph RBD volumes are raw images. libvirt 11.5 (`src/qemu/qemu_snapshot.c`,
`qemuSnapshotPrepare`) applies three rules that decide what happens to them:

1. An internal snapshot of a disk in any format other than qcow2 is refused:
   "internal snapshot for disk vdb unsupported for storage type raw".
2. A full-system internal snapshot may not leave a writable disk out:
   "internal and full system snapshots require all disks to be selected".
3. A read-only disk defaults to `snapshot='no'` at parse time, so it is left
   out and does not count against rule 2.

So any **writable** raw disk refuses the whole checkpoint. That covers every
writable Ceph RBD volume, and also raw volumes on a local pool and raw block
devices. Before this ADR the control plane accepted such a checkpoint with
`202`. The agent then got libvirt's refusal as an ordinary, retryable hypervisor
error and retried it until the checkpoint's completion budget ran out.

Options considered:

1. **A small qcow2 companion disk per VM for vmstate.** This does not work
   under libvirt. Rules 1 and 2 are about every writable disk, not about where
   the vmstate goes, so a qcow2 companion does not make the RBD disks
   acceptable. QEMU alone could do it: `snapshot-save` takes a `vmstate` node
   and a `devices` list, and QEMU's rbd driver implements internal snapshots
   as RBD snapshots. Driving that over raw QMP would reverse ADR 0005, which
   moved the agent onto libvirt.
2. **A separate vmstate object.** Pause the guest, take a libvirt external
   memory-only snapshot (`<memory snapshot='external' file='…'/>` with every
   disk `snapshot='no'`, which `qemuSnapshotPrepare` accepts), take
   `rbd snap create` of each RBD volume while the guest is still paused, then
   resume. Restore stops the domain, runs `rbd snap rollback` on each volume,
   and loads the memory image. If the memory image is stored as its own RBD
   image instead of a host file, the checkpoint stops being pinned to one
   agent. The cost is the property that made checkpoints simple: there is
   now state outside the disks. It needs its own record, an orphan sweep, a
   crash-safe order across N RBD snapshots plus one memory image, and a
   restore path validated on a real libvirt + Ceph host.
3. **Refuse checkpoints on disks that cannot hold them,** with a clear API
   error, and treat that as a documented boundary until option 2 lands.

## Decision

Option 3, now. Option 2 is the intended long-term direction.

- `POST /api/vms/{vmID}/snapshots` answers **`409`** for a QEMU VM with any
  writable attached volume whose format is not qcow2. The reason names each
  volume, says when one is Ceph RBD, and suggests detaching when every blocker
  is a data volume. Read-only volumes are ignored, matching rule 3.
  (`VMCheckpointEligibility`)
- The agent checks the live domain again before the capture
  (`DomainSnapshotXML.internalSnapshotBlockers`), because a volume can be
  attached after the request was accepted. It reports that as a **permanent**
  `ConvergenceError.unsupported`, so the checkpoint degrades at once with a
  reason that names the disk. Retrying cannot change the answer, and a capture
  that waited for the disk to be detached would record a different moment
  from the one the user asked for.
- A checkpoint that already exists is not refused afterwards. If the tag is
  present (a create whose reply was lost, then a disk attached), the agent
  treats it as captured as before.

## Consequences

- Checkpoints remain unavailable for VMs with writable Ceph RBD volumes, which
  includes every VM booted from a Ceph pool. Ceph pools therefore cannot become
  the default pool for anyone who uses checkpoints until option 2 ships.
  `distributed-storage.md`, "Snapshots and backup", says so.
- The failure is now immediate and explains itself, at the API for the normal
  case and on the checkpoint's `degraded` condition for the race.
- Raw volumes on local pools get the same clear refusal. That is a side
  benefit: they already failed the same way.
- For option 2, the checkpoint artifact (STR-150's desired-artifact shape)
  will need a vmstate location alongside its agent, and delete will need to
  remove that object as well as the RBD snapshots. Neither changes the
  artifact's identity or generation rules.
