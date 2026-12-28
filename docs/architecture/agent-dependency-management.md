# Agent dependency management

This page describes how an agent observes the host software it depends on
(SPIRE, libvirt, OVN/OVS, FRR, Ceph, storage, and runtime binaries) and how the
control plane uses those observations to gate new placement.

Strato treats host software health as a continuously observed input to
placement. The agent process is not an init system.

::: info
The agent only observes. No module asks a supervisor to start or restart a
service, and the manager performs no repair.
:::

## Ownership boundary

The statically compiled dependency registry assigns every module one ownership
mode:

| Mode | Meaning |
|---|---|
| `observeOnly` | An operator or external orchestrator owns configuration and lifecycle. Strato inspects, reports, and gates affected features. It never enables, starts, or restarts the service. This is the default. |
| `ensureRunning` | Strato may ask the declared low-level supervisor to enable, start, or restart the service, under cooldown, exponential backoff, and a bounded restart budget. No module uses it. |
| `reconcile` | Strato owns desired configuration and lifecycle. Reconciliation is level-triggered and idempotent. `site_uplink` uses it. |

Boundaries:

- Systemd remains the process supervisor for ordinary host services.
- Ceph daemon lifecycle remains with cephadm. The agent must not start or stop
  individual MON, MGR, or OSD units.
- FRR is `observeOnly`. At a BGP site the agent writes FRR's configuration (see
  [networking](networking.md#frr-s-config-at-a-bgp-site)), but not the service
  itself: the installer starts FRR, and the running agent never starts or
  restarts it.
- Configuration cannot load a plugin, supply an executable, or provide shell
  text. Host commands come from fixed module allowlists and use absolute
  executables, argument arrays, timeouts, and output limits.

## Observation and gating

The manager (`NodeDependencyManager`) rejects duplicate module IDs at startup
and runs independent checks concurrently. Modules have no dependency graph or
execution layers. Each observation reports supervisor state, installed and
daemon versions, compatibility, functional state, timestamps, a structured
failure, failure counters, and the affected capabilities.

Checks run outside the heartbeat path. Registration includes the initial
snapshot, and heartbeats carry the latest cache. A slow host command therefore
cannot cost agent liveness, and dependency transitions are bounded by the
observation interval.

The control plane persists the latest snapshot
(`agents.dependency_observations`):

- An observation older than 60 seconds is not authoritative for new placement.
- Two consecutive functional failures move a dependency from degraded to
  unhealthy. Recovery is confirmed before it returns to healthy.
- Missing units or binaries, inactive or failed supervisors, and incompatible
  versions are categorical when the module reports them as required for
  functional availability.
- Supervisor state is diagnostic metadata when an externally supervised process
  passes the module's functional probe.

A dependency transition never deletes, stops, or migrates a running workload.
It only changes admission of new work that needs the affected feature.

Gating is feature-scoped:

| Dependency | Gates |
|---|---|
| `spire` | workload-identity readiness |
| `libvirt` | new QEMU placement and QEMU-backed volume placement |
| `ovn_ovs` | overlay networking, sandbox NICs, and the per-network resolver |
| `frr` | dynamic routing |
| `ceph_client` | Ceph-backed volumes |
| `ceph_cluster` | `ceph_cluster_host`: whether the host can run daemons of the Ceph cluster that Strato manages. It is `disabled` at a site without such a cluster, and still reports what the host lacks as its reason |
| `host_memory_profile` | QEMU placement and sandbox networking |
| `host_storage`, `qemu_img`, `firecracker`, `sandbox_guest_image` | the placement backends that need them ([below](#host-storage-and-runtime-health)) |
| `site_uplink` | nothing. It reports whether the host is connected to its site's outside network, and is `disabled` on a host that needs no uplink. See [networking](networking.md) |

## Module details

**SPIRE** combines its systemd unit with the current Workload API X.509 SVID
and warns before expiry.

- A successful SVID fetch is authoritative when SPIRE runs outside systemd and
  the local unit is confirmed absent, or when the agent's install mode
  identifies a container.
- A disabled unit remains systemd-owned: disablement removes boot-time
  enablement links but does not stop the unit or prevent another unit from
  starting it.
- An inactive or failed local unit is a functional failure even while the agent
  holds a cached SVID.
- A masked unit, an invalid setting, or a unit load error is categorical. A
  failed or malformed systemd inspection is *unknown*, not missing or failed,
  and without the container marker does not prove external ownership.

**Libvirt** discovers `virtqemud.socket` or `libvirtd.socket` and reuses the
bounded daemon-version probe, including the 11.5.0 compatibility floor. A
reachable externally supervised daemon remains usable, but a known non-active
local unit is a functional failure.

**OVN/OVS** checks the package units and versions, OVN NB and local OVSDB
reads, `br-int`, and the ovn-controller southbound connection.

**Ceph** has two module families. `ceph_client` checks version, configuration,
keyring, cluster reachability, and a bounded RBD operation; on a host that
attaches RBD volumes through QEMU it also requires libvirt 11.6. `ceph_cluster`
checks what cephadm needs of a host. The cluster's own health is not a
dependency of one host: the storage controller reports it in `ceph_cluster`,
and reconciling the cluster stays with it and cephadm.

## Host storage and runtime health

The startup host preflight checks storage directories and runtime binaries once
per registration. Four Linux modules re-check the same facts on every
observation pass, so a host that loses a mount, goes read-only, or loses a
binary while connected stops advertising placement it cannot serve.

| Dependency | Checks | Withdraws |
|---|---|---|
| `host_storage` | `vm_storage_dir`, `volume_storage_dir`, and `image_cache_dir` exist, are directories, are still on the filesystem they were on when the agent first saw them, are not on a read-only filesystem, and accept a probe file | QEMU, Firecracker, and sandbox placement |
| `qemu_img` | `qemu-img` is executable | QEMU placement |
| `firecracker` | the Firecracker binary is executable, `/dev/kvm` is readable and writable, and the socket directory exists and is writable | Firecracker and sandbox placement |
| `sandbox_guest_image` | the sandbox guest base image exists | sandbox placement |

- `firecracker` is registered only where the agent built a Firecracker VM or
  sandbox runtime, and `sandbox_guest_image` only where it built the sandbox
  runtime.
- The checks never create anything. A missing directory is reported, not
  recreated, because recreating it would hide a lost mount behind an empty
  directory on the root filesystem. A device change is treated the same way:
  restore the mount, or restart the agent to accept a deliberate move.
- Each check runs on a private queue and refuses to start while an earlier one
  is still blocked, so a hung network filesystem costs one thread and reports
  `command_timed_out` instead of stacking probes.

The IDs and the `firecracker_placement` and `sandbox_placement` capabilities
are closed protocol enum values, so the agent sends them only to a control
plane that agreed to the `node-dependency/host-runtime-v1`
[protocol capability](./wire-protocol.md#capabilities). Registration is sent
before that agreement exists, so it omits them; the registration-time preflight
still gates those backends, and the agent sends a heartbeat carrying them as
soon as registration completes.

On the control plane:

- QEMU placement requires every fresh observation affecting it, so
  `host_storage` and `qemu_img` join libvirt there.
- Firecracker and sandbox placement use the registration probe as their
  authority when an agent has never reported these dependencies. Once a report
  exists, they fail closed like libvirt when it is unhealthy or older than 60
  seconds.

::: warning Control-plane downgrade
A control-plane release that does not know a reported dependency ID cannot
decode the stored agent rows. Roll agents back first: an older agent's
registration and heartbeats replace the stored snapshot. Otherwise clear
`agents.dependency_observations` for the affected rows before downgrading.
:::
