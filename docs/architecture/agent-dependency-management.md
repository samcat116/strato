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

`coredns` and `alloy` gate nothing either (see
[companion software](#companion-software)).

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
| The site's `ovn-northd` | | before 26.03; 26.03.0 to 26.03.2 (open connections keep half working after a security group rule is removed) |
| FRR | 10.0, where the site needs FRR | |
| Firecracker | 1.12 | 1.16.0 and 1.16.1 (the host can't reach a sandbox after a stop and start) |
| SPIRE agent | | before 1.15, which Strato's SPIRE server doesn't support |
| libvirt | 11.5, and 11.6 for Ceph volumes | |

The agent reads the version of `ovn-northd` from the northbound database, so it is
the one that runs. The others are those of the installed programs. A service that
hasn't been restarted since an upgrade can still run an older one. libvirt reports
both. A version that the agent can't read is not judged. Of several Firecracker
versions, the one that new sandboxes use counts.

When Strato starts to need a newer release, or a release turns out to be bad,
change the policy, `deploy/agent/install.sh` if it pins the version, and this
table.

The agent's page in the UI lists all dependencies with their versions and reasons.
The list of agents names those that don't work.

## Companion software

The installer puts three programs on a host only for Strato, and the agent reports
all of them:

- `coredns` is the resolver that the agent runs for the host's networks. It is
  unhealthy when it is missing, when the agent can't use it or write its
  configuration, or when it doesn't keep running, and `disabled` when `[resolver] enabled` is false. It doesn't
  affect `network_resolver`: the agent reports `resolverCapable` for that, and
  without it the control plane withholds the resolver from the whole site.
- `alloy` is the Grafana Alloy that the installer sets up, with its
  `spiffe-helper`. The agent looks for `strato-alloy.service`, and for an
  `alloy.service` only if Strato's installer wrote it. Without either it is
  `disabled`, so `--no-telemetry` and a host's own Alloy are fine.
- `tayga` translates for IPv6-only networks
  ([NAT64](./networking.md#nat64)). It is `disabled` unless the site has NAT64 on
  its gateway hosts, and gates no placement. The ID goes only to a control plane
  that agreed to `network/nat64-v1`.

The IDs of the first two and the `telemetry` role go only to a control plane that agreed to the
`node-dependency/companion-software-v1` protocol capability. A control plane
rolled back to a release without them can't decode the stored rows, as described
for the [host runtime](#host-storage-and-runtime-health).

## Host setup

Dependency health says whether the host works. `HostSetupPlanner` answers another
question: what would the installer of this agent's release change here? It
compares the host itself with the agent's list of host software (what
`strato-agent host-software` prints) and with the files the installer writes, for
the choices in `/etc/strato/host-setup.conf`. The host's state decides, not the
recorded version, because people also change hosts by hand.

The heartbeat carries the result (`host_setup`) and the control plane keeps it in
`agents.host_setup` until the agent registers with another version. Placement
doesn't look at it. A host that the installer didn't set up reports nothing, and one with
`mode = external` reports only that.

`strato-agent host setup` (`HostSetupInstaller`) does the steps of the same plan:

- It installs missing packages first and compares again, because a package can
  bring files that other steps look at.
- It then downloads and checks every program before it changes anything else. A
  version without a known checksum is refused. Strato has the checksums of the
  versions it chose itself. For a version that an operator chose it uses the
  published one, and such a step needs an operator.
- A step that something is in the way of has a `conflict`. A run that includes
  such a step stops before its first change.
- Steps that share a service are one group. If a group fails, or its service
  doesn't come back, its files and programs go back and the run stops. Groups that
  are done stay.
- `/var/lib/strato/host-setup.json` names the services that still have to restart
  after an interrupted run, and the last changes.
- Newer packages of Open vSwitch, OVN and FRR are steps too, marked
  `updates_packages`, because the installer takes these out of Ubuntu's automatic
  updates. The planner reads apt's lists and never refreshes them;
  `packages_checked_at` says how old they are. These steps belong to no release,
  so they don't count when the host's setup is recorded as this release's.
- Ubuntu's security updates often keep the version that a program prints. So
  whether a daemon still runs the old one is read from `/proc/<pid>/exe`, which
  Linux marks as deleted once the package has replaced the file.
- Open vSwitch's package would restart it and lose the flows. The installer holds
  that back with a temporary `/usr/sbin/policy-rc.d`, which asks the host's own
  one about everything else, and then reloads the service, which saves the flows
  and puts them back. OVN's package restarts `ovn-controller` without removing what it set up, so its own way is kept.
- `needsOperator` separates what VMs can notice from what they can't.
  `--automatic` does only the second kind. It leaves a step alone that something
  is in the way of, and with it the other steps for the same service.
- The control plane starts `--automatic` during
  [agent updates](agent-updates.md#changes-to-the-host). `makes_changes` in the
  report says that this agent can, and `recent_changes` what was done last.

`install.sh` works without an agent, so the files and the way to work out an older
host's choices exist twice. `HostSetupFilesTests` compares the files, and
`HostSetupOptionsTests` and `install-sh-test.sh` read the same example host.

## Host storage and runtime health

The startup host preflight checks storage directories and runtime binaries once
per registration. Four Linux modules re-check the same facts on every
observation pass, so a host that loses a mount, goes read-only, or loses a
binary while connected stops advertising placement it cannot serve.

| Dependency | Checks | Withdraws |
|---|---|---|
| `host_storage` | `vm_storage_dir`, `volume_storage_dir`, and `image_cache_dir` exist, are directories, are still on the filesystem they were on when the agent first saw them, are not on a read-only filesystem, and accept a probe file | QEMU, Firecracker, and sandbox placement |
| `qemu_img` | `qemu-img` is executable | QEMU placement |
| `firecracker` | the Firecracker binary is executable, `/dev/kvm` is readable and writable, the socket directory exists and is writable, and the [version](#versions) isn't too old | Firecracker and sandbox placement |
| `sandbox_guest_image` | the sandbox guest base image has a current manifest with a build for this host's CPU, and that build's kernel and initramfs exist | sandbox placement |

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
