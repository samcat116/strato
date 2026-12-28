# ADR 0015: Agents move a running VM between themselves, and the control plane records who owns it

- **Status**: Proposed
- **Date**: 2026-12-23
- **Deciders**: Sam Schmitt
- **Scope**: STR-13 (issue #353), live migration of QEMU VMs whose disks are in a site's Ceph cluster
- **Affects**: the agent protocol, the agent's reconciler, OVN port options, VM and volume placement, ADR 0001, ADR 0002

## Context

ADR 0002 put volumes on Ceph so that a VM is no longer tied to the host that
holds its disk. The remaining work to move a running VM is on the compute side:
send its memory and device state to another host, start it there, and make the
rest of Strato agree on where it now is.

Three things make that harder than a libvirt one-liner:

1. **One guest must never run twice.** Two copies write to the same RBD image
   with the same identity on the network. Ceph's `exclusive-lock` arbitrates
   between clients that cooperate; it hands the lock over on request, so it does
   not stop a second copy that was started by mistake.
2. **Strato's agents are level-triggered.** Each one converges on a list of VMs
   it owns (ADR 0001). A VM in flight is on two hosts and belongs on one of
   them, and either agent, or the control plane, may restart at any point.
3. **The hosts do not trust each other.** Today an agent can only reach the
   control plane. An open libvirtd or QEMU port on every hypervisor would give a
   compromised host control over its neighbours.

Options considered for carrying the guest:

1. **libvirt peer-to-peer migration** (`virsh migrate --p2p`). The source's
   libvirtd logs in to the target's. That needs libvirtd listening on the
   network on every host, with full control of the host behind it.
2. **libvirt's client-managed migration, with an agent on each end.** libvirt
   splits a migration into begin, prepare, perform, finish and confirm, and a
   client may run each step against a different host. Two agents can each talk to
   their own libvirtd and pass the results between them.
3. **Relaying through the control plane.** No new connectivity, but every byte
   of guest memory crosses the control plane twice, and a move takes as long as
   that link allows.

A spike on libvirt 12.0 and QEMU 10.2 confirmed option 2 end to end, with both
migration endpoints on Unix sockets and our own relay in between: 197 ms in
total for an idle 512 MB guest, 22 ms of it paused.

## Decision

Option 2.

### The record drives both sides

`POST /api/vms/{vmID}/migrate` creates a `vm_migrations` row, and at most one is
active per VM. Both agents learn about it from desired state, and report how far
they are in observed state. No new imperative message is added (ADR 0001).
Placement changes hands without a new VM generation: nothing about what the user
asked for has changed.

The directive only moves forward: `RUN`, then `CANCEL` if the user or a deadline
ends it, then one verdict for the source, `KEEP_SOURCE` or `RELEASE_SOURCE`.

Both sides stay listed until both are done, because the target must not clear
the port's options while the source still has its tap. A migration whose verdict
is known stops waiting for an unreachable agent after five minutes, so that a
dead host does not block the VM. That agent still finds the verdict in desired
state when it returns, and the VM cannot move back to it before it has acted on
it. A host with an unfinished migration can't be deregistered, adopted from or
moved to another site.

### Who may run the guest

- The **target** starts the guest at most once and then says `ARRIVED`. If it
  gives up first it says `ABSENT`, and never starts a guest under that migration
  id again.
- **`ARRIVED` always wins**, including over a cancel. The control plane moves
  the VM and its volumes to the target in one transaction, and then tells the
  source to remove what it has left.
- A **source** that has handed the guest over keeps it paused until it knows the
  target is `ABSENT`, from the target itself or from the control plane on the
  target's word. Silence is not an answer. A source that says `RETAINED` has
  not handed over and never will under that migration id, which ends the move
  without the target.
- **An operator can give the target's answer.** Cancelling with `targetIsGone`
  counts as `ABSENT`. It needs `agent:manage` on the target, which must be
  offline. It is the operator's word that the host is powered off for good. If
  the word is wrong, two copies write to the same disks.
- **Ordinary reconciliation** on both agents leaves the VM and its volumes alone
  while the migration is listed, whatever the rest of the message says. The
  control plane likewise does not read a guest missing from one report, or
  paused on the source, as a change to the VM.

Each agent writes a journal entry before each step that a restart could
misread. An agent that cannot read its journal converges no VMs, as with an
unreadable VM manifest (STR-138).

### The link between agents

The source dials the target over TLS 1.3. Each side presents its SVID and
requires the one SPIFFE id the control plane named, not just any member of the
trust domain. The target listens only while a migration to it is listed. One
connection carries the handshake messages, the other the QEMU stream, which
never leaves a Unix socket on either host unencrypted.

The target does not trust the source's domain document. It accepts only the
elements Strato itself emits, only this VM's name and UUID, and only files,
volumes and network devices it prepared for the VM. Ceph credentials are the
target's own.

### The network port

The VM keeps its logical switch port, and with it its addresses, ACLs and
security groups. During the move the port requests both chassis with
`activation-strategy=rarp`, so OVN keeps traffic on the source until the guest
announces itself from the target. Afterwards it requests the target only, and
the options are cleared when the migration closes. Neither agent ever deletes
the shared port.

### What may move

A running QEMU VM, with every disk in a Ceph pool the target can reach, between
two agents of one site. Not yet: a VM with a checkpoint (its state is in local
qcow2 files), a vTPM (its state directory is local), direct kernel boot (the
kernel is a local file), or user-mode networking.

A VM of CPU type `host` runs with the host's own CPU, so the target must have the
same model. Since STR-413 a VM can have a portable level or a named QEMU model
instead. It then moves to any host of the same vendor that offers the type. The
vendor has to match because a guest picks its workarounds and mitigations for the
vendor at boot.

## Consequences

- Hypervisors in a site need to reach each other on one more TCP port, 16510 by
  default. It carries guest memory, so it belongs on the same network as the
  overlay. The control plane does not probe the port: a move to a host that
  cannot be reached there fails and the VM stays where it is. An agent with
  `live_migration = false` is never chosen.
- **A target that dies between receiving the guest and saying so leaves the
  guest paused on the source until that host returns.** The alternative is to
  guess, and a wrong guess corrupts the disk. An operator who knows that the host
  is gone can say so.
- While a VM is moving, other changes to it are refused with `409`. Cancelling
  is always possible, and a deadline cancels a move that does not finish.
- OVN tunnels all traffic of a port that requests two chassis on a switch with a
  localnet port, so the tunnel network's MTU has to allow for the encapsulation.
- Draining a host, and moving VMs with local disks by copying them, can both be
  built on this record and link later.
