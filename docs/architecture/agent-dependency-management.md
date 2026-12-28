# Agent dependency management

Strato treats host software health as a continuously observed input to new
placement. It does not treat the agent process as an init system.

## Ownership boundary

The statically compiled dependency registry assigns every module one ownership
mode:

- `observeOnly`: an operator or external orchestrator owns configuration and
  lifecycle. Strato inspects, reports, and gates affected features. It never
  enables, starts, or restarts the service.
- `ensureRunning`: Strato may ask the declared low-level supervisor to enable,
  start, or restart the service. Cooldown, exponential backoff, and a bounded
  restart budget apply.
- `reconcile`: Strato owns desired configuration and lifecycle. Reconciliation
  is level-triggered and idempotent.

Systemd remains the process supervisor for ordinary host services. Ceph daemon
lifecycle remains with cephadm. The generic systemd adapter must not start or
stop individual MON, MGR, or OSD units. Operator-managed FRR begins as
`observeOnly`; Strato may own it only when site configuration explicitly makes
Strato authoritative for the FRR configuration. At a BGP site the agent already
writes that configuration (see
[networking](networking.md#frr-s-config-at-a-bgp-site)), but not the service
itself: the installer starts FRR, and the running agent never starts or restarts
it.

Module construction may derive desired state and an allowed ownership mode from
typed configuration. The initial SPIRE, libvirt, and OVN/OVS registry is fixed
to `observeOnly`. Configuration cannot load a plugin, supply an executable, or
provide shell text. Host commands come from fixed module allowlists and use
absolute executables, argument arrays, timeouts, and output limits.

## Observation and gating

The agent manager rejects duplicate module IDs at startup and runs independent
checks concurrently. Modules have no dependency graph or execution layers. Each
observation reports supervisor state, installed and daemon versions,
compatibility, functional state, timestamps, a structured failure, failure and
repair counters, and the affected capabilities.

Checks run outside the heartbeat path. Registration includes the initial
snapshot, and regular heartbeats carry the latest cache. This preserves agent
liveness if a host command is slow while keeping dependency transitions bounded
by the observation interval.

The control plane persists the latest snapshot. An observation older than 60
seconds is not authoritative for new placement. Two consecutive functional
failures are required to move from degraded to unhealthy, and recovery is
confirmed before returning to healthy. Missing units or binaries, inactive or
failed supervisors, and incompatible versions are categorical when the module
reports them as required for functional availability. Supervisor state remains
diagnostic metadata when an external process passes the module's functional
probe.

Gating is feature-scoped:

- libvirt gates new QEMU placement and QEMU-backed volume placement;
- OVN/OVS gates overlay networking, sandbox NICs, and the per-network resolver;
- SPIRE reports workload-identity readiness;
- FRR health gates dynamic routing only;
- future Ceph client health gates Ceph-backed volumes only;
- host storage, qemu-img, Firecracker, and the sandbox guest image gate the
  placement backends that need them (see below).

`site_uplink` (STR-434) gates nothing. It reports whether the host is connected to
its site's outside network, and is `disabled` on a host that needs no uplink. See
[networking](networking.md).

`ceph_cluster` (STR-157) gates `ceph_cluster_host`, which is whether the host can
run daemons of the Ceph cluster that Strato manages. It is `disabled` at a site
without such a cluster, and then still reports what the host lacks as its reason.

`coredns` and `alloy` gate nothing either (see
[companion software](#companion-software)).

A dependency transition never deletes, stops, or migrates a running workload.
It only changes admission of new work that needs the affected feature.

## Initial modules and rollout

The initial registry observes SPIRE, libvirt, and OVN/OVS. SPIRE combines its
systemd unit with the current Workload API X.509 SVID and warns before expiry.
A successful SVID fetch is authoritative when SPIRE runs outside systemd and
the local unit is confirmed absent, or when the agent's install mode explicitly
identifies a container. A disabled unit remains systemd-owned: disablement
removes boot-time enablement links but does not stop the unit or prevent another
unit from starting it. A failed systemd inspection without the container marker
does not prove external ownership. An inactive or failed local unit remains a
functional failure even while the agent holds a cached SVID.
Definitive load failures such as a masked unit, an invalid setting, or a unit
load error are categorical. A failed or malformed systemd inspection remains
unknown rather than being treated as missing or failed.
Libvirt discovers `virtqemud.socket` or `libvirtd.socket` and reuses the bounded
daemon-version probe, including the 11.5.0 compatibility floor. A reachable
externally supervised daemon remains usable, but a known non-active local unit
is a functional failure. OVN/OVS checks
the package units and versions, OVN NB and local OVSDB reads, `br-int`, and the
ovn-controller southbound connection.

This delivery makes fresh dependency health authoritative for affected new
placements but passes `allowRemediation: false` to the manager, even if a future
module is accidentally registered with broader ownership. Controlled repair is
enabled one dependency at a time only after the observation data shows that its
policy is safe.

## Versions

`DependencyVersionPolicy` in the agent says which versions Strato works with:

- **A minimum.** An older version lacks something Strato needs. The dependency is
  then `incompatible`, and the host gets no new work that needs it.
- **Known problems.** Such a version still works, so the dependency stays healthy
  and its reason names the problem and the release that fixes it. It blocks
  nothing, because hosts often can't get that release yet, and because an agent
  update fails when a dependency the host relied on isn't healthy.

| Software | Minimum | Known problems |
|---|---|---|
| OVN on the host | 26.03 | |
| The site's `ovn-northd` | | before 26.03; 26.03.0 to 26.03.2 (STR-411: open connections keep half working after a security group rule is removed) |
| FRR | 10.0, where the site needs FRR | |
| Firecracker | 1.12 | 1.16.0 and 1.16.1 (the host can't reach a sandbox after a stop and start) |
| SPIRE agent | | before 1.15, which Strato's SPIRE server doesn't support |
| libvirt | 11.5, and 11.6 for Ceph volumes | |

The agent reads the version of `ovn-northd` from the northbound database, so it is
the one that runs. The others are those of the installed programs. A service that
hasn't been restarted since an upgrade can still run an older one. libvirt reports
both. A version that the agent can't read is not judged.

When Strato starts to need a newer release, or a release turns out to be bad,
change the policy, `deploy/agent/install.sh` if it pins the version, and this
table.

The agent's page in the UI lists all dependencies with their versions and reasons.
The list of agents names those that don't work.

## Companion software

The installer puts two programs on a host only for Strato, and the agent reports
both:

- `coredns` is the resolver that the agent runs for the host's networks. It is
  unhealthy when it is missing, when the agent can't use it or write its
  configuration, or when it doesn't keep running, and `disabled` when `[resolver] enabled` is false. It doesn't
  affect `network_resolver`: the agent reports `resolverCapable` for that, and
  without it the control plane withholds the resolver from the whole site.
- `alloy` is the Grafana Alloy that the installer sets up, with its
  `spiffe-helper`. The agent looks for `strato-alloy.service`, and for an
  `alloy.service` only if Strato's installer wrote it. Without either it is
  `disabled`, so `--no-telemetry` and a host's own Alloy are fine.

Both IDs and the `telemetry` role go only to a control plane that agreed to the
`node-dependency/companion-software-v1` protocol capability. A control plane
rolled back to a release without them can't decode the stored rows, as described
for the host runtime below.

## Host storage and runtime health (STR-343)

The startup host preflight checks storage directories and runtime binaries once
per registration. A host that loses a mount, goes read-only, or loses a binary
while connected would otherwise keep advertising placement it cannot serve.
Four Linux modules re-check the same facts on every observation pass:

| Dependency | Checks | Withdraws |
|---|---|---|
| `host_storage` | `vm_storage_dir`, `volume_storage_dir`, and `image_cache_dir` exist, are directories, are still on the filesystem they were on when the agent first saw them, are not on a read-only filesystem, and accept a probe file | QEMU, Firecracker, and sandbox placement |
| `qemu_img` | `qemu-img` is executable | QEMU placement |
| `firecracker` | the Firecracker binary is executable, `/dev/kvm` is readable and writable, the socket directory exists and is writable, and the [version](#versions) isn't too old | Firecracker and sandbox placement |
| `sandbox_guest_image` | the sandbox guest base image exists | sandbox placement |

`firecracker` is registered only where the agent built a Firecracker VM or
sandbox runtime, and `sandbox_guest_image` only where it built the sandbox
runtime. These checks never create anything: a missing directory is reported
rather than recreated, because recreating it would hide a lost mount behind an
empty directory on the root filesystem. A device change is treated the same
way; restore the mount, or restart the agent to accept a deliberate move.
Each check runs on a private queue and refuses to start while an earlier one
is still blocked, so a hung network filesystem costs one thread and reports
`command_timed_out` instead of stacking probes.

The IDs and the `firecracker_placement` and `sandbox_placement` capabilities
are closed protocol enum values, so the agent sends them only to a control
plane that agreed to the `node-dependency/host-runtime-v1` protocol capability.
Registration is sent before that agreement exists, so it omits them; the
registration-time preflight still gates those backends, and the agent sends a
heartbeat carrying them as soon as registration completes. On the control
plane, QEMU placement already requires every fresh observation affecting it, so
`host_storage` and `qemu_img` join libvirt there. Firecracker and sandbox
placement keep the registration probe as their authority when an agent has
never reported these dependencies, and fail closed like libvirt once a report
exists but is unhealthy or older than 60 seconds.

Rolling the control plane back to a release that predates these values after
agents have reported them leaves agent rows that the older release cannot
decode. Roll agents back first: an older agent's registration and heartbeats
replace the stored snapshot without the new values. Otherwise clear
`agents.dependency_observations` for the affected rows before downgrading.

Ceph adds two different module families rather than pretending every dependency
is a unit. Client hosts check version, configuration, keyring, cluster
reachability, and a bounded RBD operation. For member and controller hosts, the
module checks what cephadm needs of a host. The cluster's own health isn't a
dependency of one host: the storage controller reports it in `ceph_cluster`, and
reconciling the cluster stays with it and cephadm.
