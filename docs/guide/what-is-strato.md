# What is Strato?

Strato is a private cloud platform: a control plane, a fleet of hypervisor
agents, and a web UI that together give you VMs, microVM sandboxes,
software-defined networking, and fine-grained access control on your own
hardware. To install it, see [Getting started](./getting-started.md).

## Components

- **Control plane** — the JSON API, PostgreSQL database, scheduler, IPAM,
  and built-in IAM. It is declarative: the database stores each workload's
  *desired* state, and agents converge on it.
- **Agents** — run on each hypervisor node and manage workloads through
  hypervisor drivers (QEMU for VMs, Firecracker for sandboxes and
  lightweight VMs). Agents dial out to the control plane over a WebSocket;
  hypervisor nodes need no inbound connectivity.
- **Web UI** — a Next.js app on the same JSON API, with in-browser serial and
  graphics consoles.
- **CLI** — `strato`, a single binary on the same API.

The [architecture overview](../architecture/overview.md) is the full map.

## What you get

### Virtual machines

Full-lifecycle VM management on QEMU with KVM acceleration on Linux
hypervisor nodes. Images carry typed artifacts per hypervisor and
architecture. VMs get cloud-init provisioning, snapshots and checkpoints,
online resize, live migration, virtio-balloon memory management, portable
[CPU types](./cpu-types.md), Secure Boot and vTPM for
[Windows guests](./windows-guests.md), and optional
[graphics consoles](./graphics-console.md).

### Sandboxes

Disposable Firecracker microVMs booted directly from OCI container images:
exec, file copy, port forwarding, snapshot, restore, and fork, with TTL-based
expiry. They are built for fast, isolated code execution alongside
longer-lived VMs. See [sandboxes](../architecture/sandboxes.md).

### Software-defined networking

OVN/OVS on Linux: multi-node overlay networks, security groups, network ACLs,
floating IPs, IPv6 with optional IPv4, DHCP, routing, and DNS zones, with the
control plane doing IPAM. See [networking](../architecture/networking.md).

### Identity and access

- **WebAuthn/Passkeys** for passwordless human login, plus API keys for
  automation and optional OIDC/SCIM federation
- **Built-in Cedar-based IAM**: policies, labels, and decision logs over an
  organization → folder → project hierarchy — no external authorization
  service to run
- **SPIFFE/SPIRE mTLS** as the only agent authentication path. Enrollment
  uses short-lived bootstrap and SPIRE join tokens; connections use
  automatically rotating SVIDs.

### Scheduling

VMs are placed across agents by resource availability with pluggable
strategies (`least_loaded` by default; `best_fit`, `round_robin`, `random`),
honoring hard constraints like hypervisor support, site pinning, and vTPM
capability.

## The stack

The server side is Swift: the control plane is [Vapor](https://vapor.codes)
on PostgreSQL, and the agent is a Swift daemon driving QEMU through libvirt,
Firecracker, and OVN. The web UI is Next.js/React. Both deployments —
single-host Docker Compose and a Kubernetes Helm chart — ship the full stack,
including SPIRE.

Workloads need Linux hypervisors with KVM; macOS is for control-plane, CLI,
and agent development.

## Use cases

- **Private cloud infrastructure** — self-hosted, multi-tenant VM
  infrastructure with real isolation between projects
- **Development and testing** — disposable environments, multiple OS
  targets, sandboxed code execution
- **Learning** — a readable, modern codebase for understanding how clouds
  are built: scheduling, SDN, IAM, and reconciliation loops in one repo

## License

Strato is released under the Functional Source License (FSL-1.1-MIT):
source-available, converting to MIT after two years.

## Next steps

- [Getting started](./getting-started.md) — install and boot your first VM
- [Architecture overview](../architecture/overview.md) — how it fits together
