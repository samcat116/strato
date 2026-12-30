# ADR 0026: Emptying a host never stops anything

- **Status**: Accepted
- **Date**: 2026-12-30
- **Scope**: #2133, taking a host out of use before work that interrupts its VMs
- **Builds on**: [ADR 0015](./0015-agents-migrate-vms-directly.md)
- **Affects**: control plane

## Context

A reboot, or a new Open vSwitch or libvirt, interrupts what runs on a host. An operator had to find out by hand
which VMs can move, move them one by one, and hope that the scheduler put nothing new there meanwhile.

Not everything can move: a VM needs its volumes in Ceph and a suitable second host, and sandboxes and Firecracker
VMs can't at all.

## Decision

**Two steps, which the API calls cordon and drain.** Cordoning stops new work on a host and changes nothing else.
Draining cordons it and moves its running VMs away. Uncordoning undoes both. The UI says "Only Stop New Work" and
"Empty Host" instead, because the other words mean nothing to people who don't come from Kubernetes.

**A drain never stops a workload.** What can't move is listed with the reason, before anything starts, and it is the
operator who decides to stop it or to accept the interruption. There is no `force`.

**The host stays cordoned after a drain**, also when it was stopped or not everything could move. Only the operator
knows when the work on the host is done.

**The control plane keeps a drain going, not the client.** The drain is a column on `agents` and one row in
`agent_drain_items` for each VM. The maintenance loop and the end of each move take it a step further. So it
outlives the browser tab and a control-plane restart.

- Two VMs move at a time. They share the host's link, and a guest that is sent more slowly than it writes to its
  memory never arrives.
- A VM whose move fails is tried three times. One for which no host has room waits ten minutes, because the next
  host may be about to come back. After that it counts as staying.
- A move that a person cancels is not tried again.
- VMs do not move back afterwards. That would double the number of moves, for a balance that placement restores by
  itself over time.

**What a VM will do is read from the VM, not from the drain.** The list shown before the drain and during it comes
from the same query, so somebody who stops a VM by hand sees it as off at once.

**The person who starts it must be allowed to move the VMs.** `agent:manage` allows cordoning and draining, but a VM
only moves when the same person has `vm:migrate` on it. Otherwise it stays, with that reason. The names of
workloads that the reader can't see are left out.

## What this leaves out

- Gateways, a site's network controller, and Ceph daemons that run on the host don't move. Taking the agent offline
  already hands over the gateways, the site's settings name its controller, and Ceph has its own procedure.
- Stopped VMs stay on the host and can't start while it is down.
- Nothing starts a drain by itself. A later step could offer it where an update needs a restart of Open vSwitch.
