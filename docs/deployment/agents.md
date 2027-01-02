# Deploying Agents

Agents run on Linux hypervisor hosts and run VMs as **libvirt domains** under
QEMU/KVM, with Firecracker as a second backend for sandboxes and microVMs. This
page covers host requirements, enrolling and installing a node, updating it,
agent configuration, and the mTLS and telemetry setup. For the native macOS
backend, which is for development only, see
[local development](../development/local-development.md#macos-native-agent).

- Agents connect **out** to the control plane; a hypervisor needs no inbound
  port from it.
- Agents authenticate **only** with a SPIFFE/SPIRE-issued X.509 SVID over mTLS.
  The control plane enrolls every node and provisions its identity in SPIRE.
  There is no token or password login, and an unattested host cannot connect.
- **libvirt 11.5 or newer** at `qemu:///system` is required for QEMU VMs. A
  node that cannot reach it, or runs an older one, does not advertise QEMU and
  receives no VM placements.

## Host requirements

| | |
| --- | --- |
| OS | Linux with systemd and KVM. Ubuntu 26.04 or another distribution shipping libvirt 11.5+; **Ubuntu 24.04 is not supported** (libvirt 10.0.0) |
| libvirt | **11.5.0 or newer**, with `qemu:///system` reachable |
| Packages | `qemu-utils`, `genisoimage`, `ceph-common`, `qemu-system-<arch>`, `ovmf`/`qemu-efi-aarch64`, `libvirt-daemon-system`, `libvirt-clients`, `swtpm`, `swtpm-tools`, plus `ovn-host`/`openvswitch-switch`/`nftables` and `frr`/`frr-pythontools` (10.0 or newer) for SDN networking |

The [install script](#one-command-install) installs and configures all of it,
on Ubuntu 26.04 or newer. It gets the packages from apt, and stops before it uses
the enrollment token if apt offers a libvirt that is too old. On another
distribution, install and configure the packages above yourself and pass
`--no-deps`.

To look up the dependency contract shipped with a particular agent version,
run `strato-agent host-software`. The command prints versioned JSON of the
package sets, release pins, checksum sources, supported platforms, version
requirements and health-check descriptions. Agent-release archive patterns
identify their release kind and architecture; sandbox guest assets require a
version-tagged release, not an agent-only main prerelease. Check publication
and the listed checksum before using an asset. The command does not probe or
change this host and does not require root or enrollment. Actual health remains
the agent's preflight and dependency observations.

**Time synchronization.** Every host needs NTP or an equivalent, such as chrony.
The agent corrects for a clock that is up to 60 seconds off when it gets an
[identity token](../architecture/guest-identity.md#jwt-svids) for a VM. When the
clocks are too far apart, the VM gets no token, and the agent logs
`Could not mint a guest identity` with the difference.

Firecracker hosts also need Linux kernel 5.3 or newer: process supervision uses
`pidfd_open` and `pidfd_send_signal`, and a custom service sandbox must allow
both system calls. The agent checks them on every registration and does not
advertise Firecracker or sandbox capability when they are blocked. The installer
brings Firecracker itself, [if you ask for sandboxes](#sandboxes-and-firecracker).

**Why 11.5.** VM checkpoints are internal snapshots of a running domain. libvirt
could not take those of a UEFI guest before 10.9, 10.10 fixed revert and
delete for the qcow2 NVRAM store, and 11.2–11.3 have a regression that breaks
revert. 11.5 is the first release clear of all of it. The installer's preflight
reports an older libvirt, and the agent's own check is **gating**: a node below
the floor reports QEMU as unavailable.

**Ceph volumes on QEMU need 11.6.** A project's RBD namespace is written as
`pool/namespace/image`, which libvirt supports from 11.6. An agent on 11.5 runs
QEMU VMs on local disks but does not advertise Ceph-volume placement. A
Firecracker-only agent may advertise Ceph without libvirt, because krbd maps
the image directly.

**libvirt configuration.** The agent owns every path under `/var/lib/strato`,
and libvirt's QEMU driver would otherwise run QEMU as `libvirt-qemu:kvm` and
chown each domain's disks to it. The installer therefore makes the agent's
account the QEMU account, by writing three keys into `/etc/libvirt/qemu.conf`
and leaving the rest of the file alone:

```ini
user = "root"
group = "root"
dynamic_ownership = 1
```

Do not switch labeling off instead (`security_driver = "none"`,
`dynamic_ownership = 0`, or `<seclabel type='none'/>`): libvirt then also stops
preparing its own runtime files, such as the swtpm socket, and the domain fails
to start.

AppArmor stays **enabled**. If a denial appears, fix the profile; do not disable
the security driver. The installer adds one rule to
`/etc/apparmor.d/local/abstractions/libvirt-qemu`, without which no VM can start
from a Ceph volume. Re-running the installer adds it to a host that lacks it:

```
/var/lib/strato/ceph/*/*/ceph.conf r,
```

Pass `--no-libvirt-config` to leave both files to your configuration
management. The flag covers the files only: the installer still enables the
socket unit and gives the agent's account its access.

**libvirt's `default` network is turned off.** On Debian and Ubuntu,
`libvirt-daemon-system` defines and autostarts a NAT network: `virbr0`, a
dnsmasq on `192.168.122.1:53`, and NAT rules. Strato never uses it, so the
installer disables its autostart and tears it down. It skips the teardown, with
a warning, if the host has running domains that might be attached to it.

**Service account.** The agent runs as **root**: the default storage, config,
and SPIRE paths are root-owned, the workload selector that the control plane
provisions is `unix:uid:0`, and the agent manages TAP devices, netlink, and
`ovs-vsctl`. To run it unprivileged, see [Privileges](#privileges).

**Service ordering.** `strato-agent.service` is ordered after, and wants, the
libvirt socket unit (`virtqemud.socket` on a modular install, `libvirtd.socket`
on a monolithic one), so a reboot cannot start the agent ahead of libvirt. It
is `Wants`, not `Requires`: when libvirt fails to start, the agent stays up and
reports the problem. On an SDN host `frr.service` starts before both
`spire-agent.service` and the agent, because the host's routes may come from
FRR. Neither waits for FRR's sessions.

**FRR.** On every SDN host the installer turns on `bgpd`, `bfdd` and `vrrpd` in
`/etc/frr/daemons` and starts FRR, so that a site can become a BGP or peered
site without a restart of FRR. Until then FRR has nothing to do, but its BFD
daemon listens on UDP ports 3784, 4784 and 7784 on every address; block those
where a host faces a network you don't trust. If `/etc/frr/frr.conf` has a
config that Strato didn't write, or the agent's config has `manage = false`
under `[frr]`, the installer says so and leaves both files alone.

On Ubuntu 26.04, AppArmor's profile for `vrrpd` lacks a permission that peered sites
need. The agent adds `capability net_raw,` to `/etc/apparmor.d/local/vrrpd` when a
host becomes part of a peered site. If you manage FRR yourself, add that line, run
`apparmor_parser --replace /etc/apparmor.d/vrrpd` and restart FRR.

### Updating host packages

Ubuntu restarts services by itself in two ways, and the installer stops both for
the ones that running VMs depend on:

- **needrestart** runs after every package update and restarts each service that
  still uses the old copy of a library. Ubuntu's own list spares libvirt and FRR.
  `/etc/needrestart/conf.d/50-strato.conf` adds `strato-agent`, `spire-agent`, Open
  vSwitch and OVN.
- **unattended-upgrades** installs security updates every day, and the packages of
  Open vSwitch and OVN restart their services when they are updated.
  `/etc/apt/apt.conf.d/52strato-unattended-upgrades` takes them and FRR out of it.
  The installer doesn't write this one with `--no-deps`.

A restart of Open vSwitch interrupts the network of every VM on the host. A restart
of the agent leaves VMs running, but their DNS stops until it is back.

#### Open vSwitch, OVN and FRR

Because Ubuntu leaves these three alone, their updates wait for you, and that
includes security updates. The agents list says **Security update waiting**, and
**Host setup** on the agent's page says which version is there and what
installing it interrupts. To install all that waits, run this on the host:

```bash
sudo strato-agent host setup
```

It looks for newer packages, says what it would do, and asks. It then updates one
of the three after the other, and checks that the new version works before it goes
on. For FRR that includes the BGP sessions that it had. If something doesn't work,
the earlier version comes back, as long as Ubuntu still has it to download. In a
test with a broken Open vSwitch, the VMs had no network for about a minute until
then. Strato never starts these updates by itself.

| Update | What VMs notice | Measured |
|---|---|---|
| Open vSwitch | Their network stops for a moment. Open connections survive. | less than 1 s |
| OVN | Nothing. DHCP and changes to networks and VMs on this host wait until the new version is connected. | no packet lost |
| FRR | At a BGP site, connections from and to outside stop until the sessions are back. Elsewhere nothing. | 13 s |

These times are from emulated test hosts running Ubuntu 26.04, with one VM's
traffic to the same host, to another host, and through BGP. A real host has more
rules to load and faster hardware, so take them as a rough guide.

- **Order:** update one host at a time. Update OVN on all hosts of a site before
  the site's central OVN service (`ovn-central`), as
  [OVN asks for](https://docs.ovn.org/en/stable/intro/install/ovn-upgrades.html).
  On a host where the package `ovn-central` is installed, both are updated
  together, so do that host last.
- **Use this command and not `apt-get`** for Open vSwitch. The package's own
  restart loses the rules that carry the VMs' traffic, and the network stopped
  for 4 to 15 seconds in the same test. The command keeps them.
- **FRR's package doesn't restart FRR**, so after an update with `apt-get` the old
  version keeps running. Host setup notices that and offers the restart.
- To keep a package as it is, run `sudo apt-mark hold frr`, for example. Strato
  then doesn't mention its updates.
- The agent doesn't look for new packages itself. It reads what Ubuntu's daily
  check found, and its page says when that was.
- On hosts that were set up with `--no-deps`, Strato doesn't look after packages.
  Ubuntu or your own tool updates them. With `--no-systemd` it can't restart these
  services, so it doesn't mention their updates: look for them with `apt-get`.

After other updates, `sudo needrestart -r l` lists what still runs with old
libraries.

To add both files to a host set up before this, run the installer again.

## Enrolling a node

Enrollment is one API call — or **Agents → Add Agent** in the web UI:

```bash
curl -X POST https://strato.example.com/api/agent-enrollments \
  -H 'Authorization: Bearer <api-key>' -H 'Content-Type: application/json' \
  -d '{"agentName": "hv-01", "organizationId": "<uuid>", "siteId": "<uuid>"}'
```

The control plane prepares the node's **workload registration entry** in SPIRE
and returns a `bootstrapCommand`: one line to paste on the host, containing one
short-lived enrollment token. The host exchanges that token for its
configuration and a one-time SPIRE join token.

- `GET /api/agent-enrollments` lists enrollments. `DELETE
  /api/agent-enrollments/:id` revokes one and removes its SPIRE entries.
- **Organization and site are required.** `organizationId` (or
  `organizationalUnitId` for a folder) names whose dedicated capacity the agent
  becomes. It runs only [that organization's or folder's
  workloads](../architecture/scheduler.md#who-an-agent-serves). `siteId` places the node in a
  [site](../architecture/networking.md), so that its networking has one owning
  OVN deployment. Every organization has a default site
  (`<org> Default Site`); create more to split capacity across availability
  zones.
- **Each site has one network controller**: the agent that authors the site's
  shared OVN topology (switches, routers, NAT). The first OVN-capable node to
  join a site without one is designated automatically. If every member is a
  user-mode (SLIRP) node, or an operator cleared the designation, the site
  reconciles **no** networks until one is set. The Sites page flags it, and
  `PUT /api/sites/:id` with `{"networkControllerAgentId": "<agentId>"}`
  designates one. Until then VM placement, VM start, and network creation at
  the site are refused.
- **The enrollment token is shown once** and stored only as a hash. Its first
  exchange consumes it before a SPIRE join token is minted, so a replay cannot
  create a second node credential.
- Enrollment fails if the control plane has no SPIRE server configured. See
  [What enrollment provisions](#what-enrollment-provisions).

The installer doesn't change the host's own network. If the host has only one
network card, see [Hosts with one network card](single-nic-ovn.md) afterward.

## One-command install

The `bootstrapCommand` from the enrollment above has one input:

```bash
curl -fsSL https://strato.example.com/api/agent-enrollments/install \
  | sudo bash -s -- 'enroll_v1_...'
```

The command downloads the installer from the control plane, tells it to install
the agent version that the control plane expects, and exchanges the
token for the agent name, WebSocket endpoint, SPIRE address, trust domain,
control-plane SPIFFE ID, and a one-time SPIRE join token. The host supplies
none of those values.

On a fresh Linux host the installer:

1. detects the OS and architecture, downloads the `strato-agent` and
   `spire-agent` binaries, and verifies their checksums,
2. installs the host packages listed under
   [Host requirements](#host-requirements),
3. configures `/etc/libvirt/qemu.conf` and enables the libvirt socket,
4. attests the node to SPIRE with the join token,
5. writes `/etc/strato/config.toml` and sets up host telemetry,
6. enables `strato-agent.service`, so the node survives reboots,
7. runs a host preflight, which reports a libvirt older than 11.5 as `[MISS]`.
   The preflight is a summary, not a gate: the install completes either way, so
   read its output.

The exchange result is stored at `/var/lib/strato/enrollment-bootstrap-v1` with
mode `0600`. Running the same command again on that host resumes a partial
install with the original join token. Another host cannot use the consumed
token and needs a new enrollment.

Useful flags (`--help` lists them all):

- `--network-mode user` — skip OVN/OVS packages (dev/test, no SDN)
- `--version vX.Y.Z` — another agent version than the one the control plane
  expects; `main-<12 hex>` is a main prerelease. A control plane without a
  published version, such as a local build, installs the latest release
- `--no-systemd` — install the binary + deps but don't manage a service
- `--no-deps` — you manage host packages yourself
- `--no-libvirt-config` — install libvirt but leave `/etc/libvirt/qemu.conf`
  to your configuration management (see
  [Host requirements](#host-requirements) for what it must contain)
- `--trust-bundle PATH` — pin the SPIRE trust bundle instead of
  trust-on-first-use bootstrap
- `--enable-guest-identity` — leave this off. It is an experiment with SPIRE
  delegated identity that only `strato-agent spiffe-delegated-probe` uses, and
  it grants strato-agent access to every SVID in the node's SPIRE cache.
  [Certificates for VMs and sandboxes](./guest-identity.md) don't need it.
- `--no-telemetry` — skip the host telemetry stack
- `--sandbox-guest` — also install what the host needs to
  [run sandboxes](#sandboxes-and-firecracker): Firecracker and the guest image
- `--ceph-cluster` — also install what the host needs to run a part of the site's
  [Ceph cluster](./ceph.md): cephadm, Podman, LVM2, chrony and an SSH server
- `--uplink-link`, `--uplink-loopback`, `--uplink-loopback6` and
  `--uplink-as-number` — set up a [host with only routed links](#hosts-with-only-routed-links)

The installer checks what it can before it exchanges the token: that it runs as
root, that apt offers a new enough libvirt, and that the agent version has a build
for this host. A host it refuses can use the same command again once that is fixed.

The installer is **Linux-only**, as are `spire-agent`, systemd, and KVM.

### Running the installer again

A host keeps the choices it was first set up with. The installer writes them to
`/etc/strato/host-setup.conf` and reads them when it runs again, so a host that
was set up with `--no-telemetry` doesn't get telemetry because the second
command didn't repeat the option. On a host from before this file existed, the
installer works the choices out from what is there.

- An option you give now replaces the earlier choice.
- To undo a choice that has no opposite option, such as `--no-telemetry`, change
  its line in the file, or add `--reset-options` to forget all earlier choices.
- A version you choose with `--spire-version`, `--alloy-version` or
  `--spiffe-helper-version` stays too. Remove its line to follow the version that
  Strato expects.
- `--trust-bundle` keeps its copy in `/etc/spire/bundle.pem`. When the host moves
  to another trust domain, give the option again with that domain's bundle.
- `--version`, `--strato-agent-bin` and `--skip-preflight` count for one run.

### When a host's setup is behind

A new agent version can expect more from its host than an older installer set up,
such as a newer CoreDNS or another line in a service. The agent compares its host
with what the installer of its version would set up, a few seconds after it starts
and then every ten minutes. **Host setup** on the agent's page lists what would
change, and what was changed last. The agents list says which hosts are behind.

Where automatic updates are on, Strato makes the changes that nobody notices
itself, such as a newer CoreDNS or Alloy. It does so during an agent update, or
afterwards if a host is still behind, on one host at a time. If that fails, it
stops there: the agent's page says why, and no other host changes until you cancel
the assignment.

Everything else waits for you: what VMs can notice, such as a restart of FRR, a
step that something is in the way of, and every change on a host without automatic
updates. Run this on the host:

```bash
sudo strato-agent host setup
```

It shows what it would install, change and restart, says what each step
interrupts, and asks before it starts. It needs no enrollment token, keeps the
choices of the first run, and changes only what differs. If a step fails, it puts
back what that step changed, and you can run it again. Set up one host at a time,
so that a problem stays on that host.

| Option | What it does |
|---|---|
| `--dry-run` | Shows the changes and stops there. It doesn't look for newer packages first, as a run does. |
| `--yes` | Doesn't ask. |
| `--automatic` | Does only the steps that nobody notices, and leaves the rest. Doesn't ask either. |
| `--json` | Prints the result for programs. |

- The command doesn't change or restart `strato-agent`. When a changed setting
  counts only from the agent's next start, it says so. VMs keep running during
  that restart.
- It installs newer packages of [Open vSwitch, OVN and FRR](#open-vswitch-ovn-and-frr),
  and keeps the libvirt that the host has. If one of the four is too old and
  Ubuntu has no version that fits, or a file is managed by something else, it
  changes nothing and says what is in the way.
- The steps are those of the program you run. To see what a new version would
  change before you update, run `sudo ./strato-agent host setup --dry-run` with a
  downloaded one.
- Strato's programs and the sandbox guest image belong to root. Earlier versions
  left some of them with the user ID from the archive they came in, and the command
  gives those back to root.
- The last changes are recorded in `/var/lib/strato/host-setup.json`. A
  replaced `spire-agent` stays beside the new one, as `spire-agent.prev`.

A host that is behind keeps working: placement doesn't look at this. What the host
must have is checked separately, under
[Dependencies](../architecture/agent-dependency-management.md). The comparison
reads files and versions, and changes nothing. It leaves alone what you changed in
a file or a service drop-in yourself, and what the first run's options left out. It doesn't cover
spire-agent's own configuration and the sandbox guest image.

### Sandboxes and Firecracker

A host runs [sandboxes](../architecture/sandboxes.md) if it has KVM, the sandbox
guest image and Firecracker. Check **Run sandboxes on this host** when you add the
agent in the web UI, or give the installer `--sandbox-guest`. On a host that
already runs, run [the installer again](#running-the-installer-again) with that
option. The guest image is part of version-tagged releases only, so the installer
refuses the option with a main prerelease.

Strato installs one tested Firecracker version, 1.19.0, and checks it against a
checksum in the installer. Each version has its own folder,
`/usr/local/lib/strato/firecracker/<version>`, with `firecracker` and `jailer`.

**A Firecracker of your own stays.** If the host has one in `/usr/local/bin` or
`/usr/bin`, or `firecracker_binary_path` names one, Strato uses that and installs
none.

**Updates keep saved sandboxes.** A snapshot loads only in a Firecracker with the
same state format, and that changes with nearly every release: 1.16 uses 11.0.0,
1.17 and 1.18 use 12.0.0, and 1.19 uses 13.0.0. So when a newer agent brings a
newer Firecracker, the earlier folder stays:

- New sandboxes use the new version from the agent's next start.
- Running sandboxes go on in the version that they started with.
- A suspended sandbox wakes in the version that suspended it, and a snapshot is
  restored or forked in the version that took it. The sandbox stays on that
  version until you recreate it.

If the version that a snapshot needs isn't on the host, the agent refuses before
it stops anything, and names the version if the snapshot has it. Put
`firecracker` and `jailer` of that version in its folder, and the agent goes on by
itself within a few minutes. A request to restore a sandbox in place is refused at
once instead: restart the agent once the version is there, and ask again. A
running sandbox whose version is gone can't be suspended, so
[stopping it](../architecture/sandbox-suspension.md) pauses it.

An exported snapshot can go to any host that has its version, as the main one or
beside it. The agent reports its versions when it connects, so restart it after
you add one by hand.

Strato never deletes an earlier version. You can, once no suspended sandbox or
snapshot on the host needs it.

**Moving from your own Firecracker to Strato's.** Move yours into the folder of
its version, so that saved sandboxes still find it. For 1.16.2:

```bash
sudo install -d /usr/local/lib/strato/firecracker/1.16.2
sudo mv /usr/local/bin/firecracker /usr/local/bin/jailer \
  /usr/local/lib/strato/firecracker/1.16.2/
sudo strato-agent host setup
sudo systemctl restart strato-agent
```

Use the folder name that `firecracker --version` prints, without the `v`. If the
agent's config has `firecracker_binary_path` or `sandbox_jailer_binary_path`,
remove them first. Running sandboxes survive the move and the restart. A host
that was set up without `--sandbox-guest` needs the installer with that option
instead of `host setup`.

### Peered gateway witness

At a peered site with two usable gateway hosts, loss of the peer's OVN
tunnels does not distinguish a failed peer from a locally cut-off network
controller. Unlike BGP sites, the hosts' BGP session is with each other;
the shared VRRP address is also not independent evidence.

To opt into a local-reachability check, set the following in
`/etc/strato/config.toml` on each host that might be the site's network
controller (merge into the existing section if present):

```toml
[host_uplink]
peered_gateway_witness = "192.0.2.1"
```

Replace the example with the IPv4 address of an independently powered router
on the actual shared peering subnet, reachable through the very same LAN
interface that carries this host's peering address. Verify that it answers
normal broadcast ARP requests from both hosts, continues to answer after
either peer loses power, and becomes unreachable to a host when that host's
peering LAN path is cut. Do not choose another Strato host, the shared VRRP
address, a proxy-ARP address, or a router on a management interface. The agent
rejects a witness off the peering subnet or on an ambiguous link and never
infers one from default routes. Nothing in ARP authenticates a router or proves
upstream transit; use a trusted peering LAN, and do not enable this feature
where that failure-domain assumption does not hold.

**Default behavior is unchanged when this field is omitted:** tunnel-only
takeover remains enabled and the controller logs a warning that protection is
unavailable. Existing peered sites without a suitable independent router
retain normal failover, but the local-cutoff ambiguity remains. LAN and BGP
sites ignore the setting. Adding only this field does not select a new provider
bridge; existing operator-defined bridge mappings are still discovered and kept.

With the field set, the controller will keep the remote gateway on its
current host if the witness is invalid or unreachable, retrying rather than
assuming the peer is dead. This deliberately trades some availability for
avoiding unsafe takeover: a failed witness concurrent with a peer failure
can prevent recovery until the witness returns. A fresh answer is required
for each takeover attempt. Check logs for withheld takeovers, rather than
treating the setting as proof of correct failover. Configure and validate it
on a disposable two-host peered lab before enabling it on working sites:
cut the controller's peering connection, then restore it and separately power
off the remote host, and measure actual routed traffic and gateway ownership
in both cases. Removing the setting restores legacy behavior after the agent
reloads its config. No real two-host dataplane validation is implied by the
automated OVSDB and synthetic ARP fixture tests.

### Hosts with only routed links

At a BGP site a host can have nothing but links to its upstream routers: no
address on a shared network, only a loopback that BGP announces. Such a host
can't reach the control plane before FRR has its first config, so the installer
writes one from these flags:

```bash
... | sudo bash -s -- 'enroll_v1_...' \
  --uplink-link enp1s0f0 --uplink-link enp1s0f1 \
  --uplink-loopback 10.255.0.1 --uplink-as-number 64512
```

- `--uplink-link` names a link to an upstream router, once per link. The session
  needs no addresses on the link. For a router that does need them, add its
  address: `--uplink-link enp1s0f1=192.0.2.1`.
- `--uplink-loopback` and `--uplink-loopback6` are the host's own addresses.
- `--uplink-as-number` is the site's AS number. It must match the site's uplink
  settings.

The first three go into `[host_uplink]` in `/etc/strato/config.toml`; a section
that is already there stays as it is. The first config announces only the
loopback, and the agent replaces it with the site's settings after its first
sync. The host keeps its last working config on disk, so it comes back after a
reboot even when the control plane is down.

Before you run the installer:

- The host needs some way to download the installer and packages, such as a
  temporary address. Remove it afterwards. The installer sets up FRR before it
  contacts the SPIRE server, so that server may be reachable only through FRR.
- Bring the links up at boot with netplan or systemd-networkd, with link-local
  IPv6 and without DHCP or an address. FRR doesn't bring a link up.
- The upstream routers must accept the session and announce a default route, or
  at least routes to the control plane and the SPIRE server.

The installer waits up to 30 seconds and prints the state of each session. If
none comes up, fix the cause before you reboot. This command tries again, and
replaces the first config if the AS number was wrong:

```bash
sudo strato-agent setup-frr --config-file /etc/strato/config.toml --as-number 64512
```

When systemd-networkd starts, it deletes routes, next hops and rules that it
didn't make, and FRR doesn't put its own back. Strato therefore writes
`/etc/systemd/networkd.conf.d/50-strato-frr.conf` when it first configures FRR,
which makes networkd leave them alone. If you manage FRR yourself, set
`ManageForeignRoutes=no` and `ManageForeignNextHops=no` too, or a networkd
package update cuts the host off.

### State and configuration

The installer writes `/etc/strato/config.toml`, if absent, with the control
plane URL, the network mode, and a `[spiffe]` block that points at the SPIRE
Workload API socket. It pins the enrolled name on the service's command line
with `--agent-id`. The agent keeps **no credential on disk**: its identity is
the short-lived SVID that it fetches from SPIRE on every start, so restarts and
reboots need no bookkeeping.

If the node's SPIRE identity is revoked (the enrollment was deleted, or the
agent was deregistered), the connection is refused and the agent exits with
instructions. Enroll the node again to provision it anew.

### Privileges

The default storage, config, and SPIRE paths (`/var/lib/strato`, `/etc/strato`,
`/etc/spire`) are root-owned, and the default workload selector is
`unix:uid:0`, so run the agent as root. To run it unprivileged:

- pass `--config-file` and `--vm-storage-dir` pointing at writable locations,
- set `SPIRE_AGENT_SELECTORS` on the control plane to match the uid,
- set `user` and `group` in `qemu.conf` to that account, and add it to the
  `libvirt` and `kvm` groups. The installer does this when you change
  `AGENT_USER` at the top of the script.

## Release binaries and the agent manifest

Every tagged release publishes one **combined** tarball per platform, each with
a `.sha256` file that the installer and the agent update flow verify:

| Asset | Platform |
| --- | --- |
| `strato-linux-x86_64.tar.gz` | Linux x86_64 (static Swift stdlib; no toolchain needed on the host) |
| `strato-linux-arm64.tar.gz` | Linux arm64 (static Swift stdlib) |
| `strato-macos-arm64.tar.gz` | macOS Apple Silicon (development) |

Each tarball contains `strato-control-plane`, `strato-agent`, and the `strato`
CLI. There is no agent-only asset: the installer and the update flow extract
only the `strato-agent` member.

A release also publishes the CLI alone, for workstations, as
`strato-cli-<os>-<arch>.tar.gz` (`linux-x86_64`, `linux-arm64`, `macos-arm64`)
with its own `.sha256`. These assets are not in `agent-manifest.json` and are
never served as an agent update. The Homebrew tap
([`stratocloud/homebrew-strato`](https://github.com/stratocloud/homebrew-strato))
installs them; a stable tag updates its formula, and prereleases are skipped.

All three binaries are **stripped**, so a crash on a node gives addresses, not
function names, when you enable the Swift backtracer
(`SWIFT_BACKTRACE=enable=yes` in the unit). `strato-agent --version` and
`agent-manifest.json` report the release's `gitSHA`, which identifies the code
that crashed; releases publish no debug symbols. The container images are not
stripped.

### agent-manifest.json

Each release also publishes `agent-manifest.json`, a machine-readable pointer
to the release's binaries. The latest release's manifest is always at a stable
URL:

```
https://github.com/samcat116/strato/releases/latest/download/agent-manifest.json
```

```json
{
  "schemaVersion": 1,
  "version": "v1.2.3",
  "gitSHA": "abc123...",
  "assets": [
    {
      "os": "linux",
      "arch": "arm64",
      "asset": "strato-linux-arm64.tar.gz",
      "url": "https://github.com/samcat116/strato/releases/download/v1.2.3/strato-linux-arm64.tar.gz",
      "sha256": "…",
      "size": 123456789,
      "agentBinaryPath": "strato-agent"
    }
  ]
}
```

The control plane reads it to find the download URL and checksum for an agent's
platform when it tells that agent to update. `agentBinaryPath` is the tarball
member to extract.

The URLs are absolute. For a mirror, serve a rewritten `agent-manifest.json`
that points at itself and set `AGENT_UPDATE_ARTIFACT_BASE_URL` on the control
plane; agents need no change.

## Running in Docker (Linux)

The published agent image (`ghcr.io/samcat116/strato-agent`) is not a
standalone hypervisor installation. There is no supported Docker deployment
recipe for the agent: a container would need an externally configured host,
including libvirt, the host network and OVS, DNS, and a SPIRE Workload API
socket for its enrolled identity. Publishing the image does not configure
those dependencies or prove that VM networking works.

Use the [one-command install](#one-command-install) on the Linux hypervisor
instead. Docker Compose can still run the control plane independently.

## Running as a systemd service (Linux)

The [install script](#one-command-install) writes and enables this unit. Write
it by hand only if you installed the binary some other way. The agent must not
start before `spire-agent`, which provides its mTLS credential, nor before
libvirt (`virtqemud.socket` on a modular install, `libvirtd.socket` on a
monolithic one):

```ini
# /etc/systemd/system/strato-agent.service
[Unit]
Description=Strato Agent
After=network-online.target spire-agent.service virtqemud.socket frr.service
Wants=network-online.target virtqemud.socket
Requires=spire-agent.service

[Service]
# The name this node was enrolled under. Without it the agent uses the hostname.
ExecStart=/usr/local/bin/strato-agent run --config-file /etc/strato/config.toml --agent-id hv-01
Restart=on-failure
RestartSec=10
# Signal only the agent on stop, never the whole cgroup — see below.
KillMode=process
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
```

::: danger `KillMode=process` is required
Hypervisor processes share the agent's cgroup. With systemd's default
`KillMode=control-group`, every stop, restart, or automatic
`Restart=on-failure` of the agent would kill every VM on the host. VMs outlive
the agent, which adopts them again when it starts.

The same goes for the host's DNS resolver: VMs can look up names while the agent
restarts. If the agent stays away, their DNS stops after 30 minutes.

If a unit lacks the directive, re-run the install script, or add `KillMode` and
`TimeoutStopSec` by hand and run `systemctl daemon-reload` **before** the next
restart.
:::

## A node that was offline too long

A node's SPIRE certificate lasts an hour and renews while `spire-agent` can
reach the SPIRE server. If the node is off, or cut off from the server, for
longer than that, the certificate expires. The node then can't rejoin by itself,
because its join token worked only once. The agent stays offline, and
`journalctl -u spire-agent` shows:

```
failed to attest: join token does not exist or has already been used
```

Renew the node's credentials with **Renew Credentials** on the agent's page,
`strato agent renew-credentials <agent-id>`, or the API:

```bash
curl -X POST https://strato.example.com/api/agents/<agent-id>/actions/renew-credentials \
  -H 'Authorization: Bearer <api-key>'
```

This needs the `agent:renewCredentials` permission. System admins have it, and
other people only through a policy that allows it, because the result gives
access to the configuration of everything placed on the node.

Run the returned `bootstrapCommand` on that node within an hour. It replaces the
node's SPIRE identity and restarts `spire-agent` and `strato-agent`. It doesn't
change anything else on the host. The agent keeps its record and everything
placed on it. Don't deregister and enroll the node again: that deletes the
record its VMs are placed on.

- The command refuses to run on any other node, before it changes anything there
  or uses up the token. If it can't tell which agent the host runs, it says which
  file to write the name to.
- If another organization's workload lands on the node before you run the command,
  the control plane refuses it. Request it again. A system admin has to do that,
  as for any other management of a node that hosts another organization's workloads.
- The SPIRE server's CA rotates within a week. If the node was off for longer and
  was installed with `--trust-bundle`, its copy may be out of date. Add
  `--trust-bundle PATH` with a current one to the end of the command.
- If another supervisor runs the agents instead of the installer's systemd units,
  the command stops `spire-agent`, updates its configuration, and leaves the
  restarts to you. A `spire-agent` that the
  installer didn't set up needs the join token put in its own configuration.

The control-plane host in the Compose deployment recovers from the same
situation by itself.

## Updating agents

The control plane compares each agent's reported build version against its
target version (its own version, or `AGENT_TARGET_VERSION` when agents are
pinned separately) and shows an **Update available** badge on the Agents page
when they differ.

### Remote update (bare-binary installs)

For agents installed as a bare binary under systemd (the install-script
layout), click **Update** on the agent row or detail page — or call the API:

```bash
curl -X POST https://strato.example.com/api/agents/<agent-id>/actions/update \
  -H 'Authorization: Bearer <api-key>' -H 'Content-Type: application/json' -d '{}'
```

The call returns `202 Accepted` as soon as the target version is recorded on
the agent: the update is desired state, not a command, so it rides the agent's
next desired-state sync and survives a disconnected agent or a control-plane
restart. On every sync the control plane resolves the artifact for the agent's OS and
architecture from the release's [`agent-manifest.json`](#agent-manifest-json).
For a release without a manifest it falls back to the
`strato-<os>-<arch>.tar.gz` name and its `.sha256` file.
`AGENT_UPDATE_ARTIFACT_BASE_URL` points both at a mirror. The agent then:

1. downloads the artifact into a staging workspace next to its own binary,
2. verifies the SHA-256 checksum and extracts the `strato-agent` member,
3. runs the staged binary's `--version` as a sanity probe, and has it check
   that this host has what the new version needs,
4. preserves the current binary as `strato-agent.prev`, starts a guard from it,
   and atomically renames the new one over its own executable path,
5. shuts down cleanly and exits with code 75 so systemd
   (`Restart=on-failure`) starts the new binary.

After a 202, poll `GET /api/agents/<agent-id>` for the requested version,
a cleared `updateDesiredVersion` and no `updateFailureReason`. Check for a
withdrawn or replaced assignment separately. Registration and
`updateAvailable: false` can precede the 60-second health check. A managed
Ceph host can still be loading its cluster role at that point. See the
[verification rules](../architecture/agent-updates.md#observation-and-decision-rules).

| Field | Meaning |
| --- | --- |
| `updateDesiredVersion` | The assigned version; clears on convergence |
| `updateBlockedReason` | Agent blocker or pending verification evidence, including a managed Ceph probe |
| `updateFailureReason` | A terminal failure |

A failure before the final rename (download error, checksum mismatch, failed
probe, host not ready) leaves the running binary untouched. If the new version
needs something that the host doesn't have, such as a newer Open vSwitch, the
Agents page names it. Install it, then click **Update** again. To check a host
for the version that it runs now, use
`strato-agent check-host --config-file /etc/strato/config.toml`.

If the new agent doesn't start, doesn't connect or fails its health check, the
host goes back to the previous agent by itself. That takes about 5 minutes for
an agent that doesn't start or connect. The Agents page then says why, and the
host doesn't try that version again until you click **Update** again. While this
is being decided, a service named `strato-agent-update-guard` runs on the host;
`journalctl -u strato-agent-update-guard` shows what it did. A control plane
that is away during the update doesn't make a host go back.

This needs systemd, and an agent that already has the guard: the first update
from an older version isn't watched. To go back by hand:

```bash
sudo cp /usr/local/bin/strato-agent.prev /usr/local/bin/strato-agent.new
sudo mv /usr/local/bin/strato-agent.new /usr/local/bin/strato-agent
sudo systemctl restart strato-agent
```

A manual update and the
[auto-update rollout](../architecture/agent-updates.md) share one assignment per
agent. The rollout counts manual updates that are in flight, and by default waits
for them.

Automatic updates restart one host at a time and take 2 to 2.5 minutes each. For a
large fleet, set `AGENT_UPDATE_HOSTS_AT_ONCE` on the control plane (Helm:
`strato.agentUpdates.hostsAtOnce`). One host then tries each version out before the
others follow, at most 10% of a site's hosts restart together
(`AGENT_UPDATE_SITE_PERCENT`, Helm: `strato.agentUpdates.sitePercent`), and a failed
update stops the rollout until you cancel it. See
[Several hosts at once](../architecture/agent-updates.md#several-hosts-at-once).

If an update can never land — a bad artifact, or a host that died mid-swap —
withdraw the assignment rather than waiting it out:

```bash
curl -X DELETE https://strato.example.com/api/agents/<agent-id>/actions/update \
  -H 'Authorization: Bearer <api-key>'
```

(or **Cancel** on the agent's auto-update card). This works while the agent is
offline, which re-issuing the update does not.

To see what an update does to each host before you start it, use
[**System > Updates**](./overview.md#new-releases). In general:

- The agent disconnects briefly and registers again on restart.
- Running VMs keep running and are adopted again: libvirtd owns QEMU domains and
  survives the agent, and Firecracker VMs are found through their API sockets.
- With automatic updates on, Strato also makes the
  [changes that nobody notices](#when-a-host-s-setup-is-behind). Without them,
  only the agent changes.
- **Sandboxes are not guaranteed to survive.** While the agent hosts sandboxes,
  the endpoint refuses unless you pass `{"force": true}`. That is the only
  refusal `force` waives.
- An agent that already reports the target version is always refused.

::: details Explicit artifacts, for air-gapped deployments or unreleased builds
`{"artifactUrl": "...", "sha256": "<hex>"}` skips artifact resolution and hands
the agent exactly that file. An explicit artifact is arbitrary code that the
host runs as the agent, so it needs the `agent:updateArtifact` permission.
System admins have it; others only through a policy that allows it.

- The URL must be reachable *from the agent host*. A `file:///path/on/the/host`
  URL works for an artifact that is already on the node.
- The default shape is the release tarball. Add `"artifactKind": "binary"` for
  a bare `strato-agent` executable, or `"tarballMember": "..."` when the binary
  is at another path in the tarball.
- Pass `"targetVersion"` whenever the artifact's binary reports a version other
  than the deployment target, and always when the deployment has no target.
  Convergence means "the agent registered at this version", so a version that
  never shows up leaves the update recorded as failed after its health budget.
:::

**Main-branch builds cannot be updated remotely.** Every main image reports its
version as `main`, so the control plane cannot tell an updated agent from one
that was not, and it refuses to assign a target that the agent already reports.
Update between main builds by replacing the binary on the host or pulling a new
image, or deploy tagged releases.

### Upgrading spire-agent

Updating `strato-agent` does not touch the `spire-agent` that `install.sh` put
next to it. When the control plane moves to a newer SPIRE, upgrade the server
first ([Compose](./docker-compose.md#upgrading-spire),
[Kubernetes](./kubernetes.md#upgrading-spire)), then run this on each node:

```bash
curl -fsSL https://strato.example.com/api/agent-enrollments/install \
  | sudo bash -s -- --upgrade-spire-agent
```

It needs no enrollment token. It installs the `spire-agent` version that belongs
to your control plane's build, and restarts only `spire-agent`. The node keeps its
identity, `strato-agent` keeps running, and VMs are not affected. If the new
version doesn't become healthy, the script puts the old one back. The previous
binary stays at `/usr/local/bin/spire-agent.prev`.

Nodes on 1.9.6 can go to 1.16.1 directly. SPIRE only promises that a server works
with agents one minor version older, so don't leave nodes behind for long. The
server lists what each node runs, as `Agent version`, for agents from 1.14.3 on:

```bash
docker compose exec spire-server spire-server agent list

# on Kubernetes
kubectl exec strato-strato-control-plane-spire-server-0 -c spire-server -- \
  /opt/spire/bin/spire-server agent list
```

[`strato-agent host setup`](#when-a-host-s-setup-is-behind) updates `spire-agent`
in the same way, to the version that belongs to the agent's build.

If `spire-agent` runs in a container or under another supervisor, change its image
or binary there instead.

### Emptying a host

Updating an agent doesn't interrupt VMs, but a reboot of its host does, and so
can a new version of Open vSwitch or libvirt. Before such work, open the host's
page and choose **Empty Host**, or use the CLI:

```bash
strato agent drain <agent-id>          # shows the plan, asks, and starts
strato agent drain-status <agent-id>   # what has moved, and what has to stay
strato agent stop-drain <agent-id>     # starts no more moves
strato agent uncordon <agent-id>       # puts the host back to work
```

The host then gets no new VMs, sandboxes or local volumes, and its running VMs
move to other hosts of the site without stopping, two at a time. Strato never
stops a workload for this. You see what can't move, and why, before anything
starts:

- VMs with a volume that isn't in Ceph, and Firecracker VMs
- VMs that you aren't allowed to move (`vm:migrate`)
- sandboxes

It also lists VMs that can't move right now, because no other host has room or
[is suitable](#live-migration-between-hosts), or an earlier change to them isn't
applied yet. You can start anyway: Strato tries these for ten minutes, and then
they stay too.

Stop what stays yourself if they need a clean shutdown. Otherwise the work on the
host interrupts them. Then do the work:

1. Emptying a host doesn't move its network roles. If it is a gateway, take it
   offline with `strato agent force-offline <agent-id>`, so that another host
   takes over first. If it is the site's network controller, choose another one
   for the site, or accept that network changes wait until it is back.
2. If the host is part of a Ceph cluster that Strato runs, follow Ceph's own
   procedure for taking a host down as well.
3. Do the work, and wait until the agent is online again. If you took it offline
   in step 1, run `strato agent resume <agent-id>` first.
4. Run `strato agent uncordon <agent-id>`, or choose **Take New Work Again**.

The host takes no new work until step 4, even if everything on it has left. VMs
that moved away don't come back by themselves.

To stop only new work and move nothing, use `strato agent cordon <agent-id>`. All
of this needs `agent:manage` on the agent.

### Docker / Kubernetes (managed externally)

An agent in a container refuses remote updates and reports "managed externally"
as its `updateBlockedReason`: the external supervisor must replace the image.
This describes update behavior, not a supported container deployment recipe
(see [Running in Docker](#running-in-docker-linux)).

The agent image sets `STRATO_INSTALL_MODE=container`, and an agent also detects
a container (`/.dockerenv`, container cgroups) without it. In this mode the
agent also treats the host's `spire-agent` as supervised elsewhere, and relies
on the mounted Workload API socket.

### Moving a site to the shared uplink switch

Projects with external access at a site share one OVN switch to the provider
network. A project that still has an uplink switch of its own
(`ls-ext-<key>`) keeps it until you move it. Both layouts work on a LAN, but
failover between gateway hosts needs the shared one. At a site that is routed
over BGP or between hosts, projects move by themselves and are not checked. The
site's Uplink dialog names a project that couldn't move, and why.

1. Update all agents of the site.
2. Give the site a range of uplink addresses if it has none: **Sites**, the site's
   menu, **Uplink Addresses**. This changes the address of project routers and drops
   their open connections, so do it before the move and update static routes that
   point at the old address.
3. In the same dialog, choose **Move to Shared Switch**, or call
   `POST /api/sites/{id}/uplink-addresses/move`.

The site's network controller moves one project at a time. Uplink addresses and
floating IPs stay the same. Traffic between the project and the outside, and to
other projects, stops briefly: up to 0.5 seconds in a lab with emulated hosts, where
an open TCP connection survived. Traffic inside a project isn't affected.

Each project is checked after its move. If one of its addresses stops answering, the
project goes back to its own switch after 5 to 10 seconds, the dialog shows the
reason, and the remaining projects wait. Fix the cause and choose **Move to Shared
Switch** again. An agent that restarts, or a new network controller, finishes or
takes back a move that was under way.

A project isn't moved when its uplink address doesn't answer beforehand, or when
someone added ports, ACLs or other settings to its old switch (`ls-ext-<key>` in
`ovn-nbctl show`). The dialog says which. A VLAN tag on the old switch's port is
kept, but all projects at the site need the same one.

Move the projects while the site's uplink is a LAN. At a routed site the network
controller can't reach a project whose gateway is on another host to check it, so it
doesn't move that project.

## Configuration

Most settings have platform defaults; see
[`agent/config.toml.example`](https://github.com/samcat116/strato/blob/main/agent/config.toml.example)
for the full list (storage directories, network mode, SPIFFE/mTLS).
Configuration precedence is command-line flags, then process environment
variables, then the TOML file. Environment names use the uppercased key path
joined with underscores: `control_plane_url` becomes `CONTROL_PLANE_URL`, and
`trust_domain` under `[spiffe]` becomes `SPIFFE_TRUST_DOMAIN`. Set array values
as comma-separated strings, such as
`HOST_UPLINK_LINKS=enp1s0f0,enp1s0f1`. Invalid known environment
values stop startup instead of falling back to TOML. Environment variables are
read from the process at startup; the agent does not load `.env` files or
reload configuration while running.

`qemu_memory_overhead_mb` controls the QEMU process allowance above current
guest RAM. It defaults to 512 MiB and accepts 128–4096 MiB. On a host with the
cgroup-v2 memory controller, the agent applies guest RAM plus this allowance as
libvirt's persistent and live hard memory limit. The allowance protects the host
from VMM overhead or runaway process memory; it is included once in scheduling
and host admission, while tenant quota counts guest RAM only. A host without
that controller logs one warning and runs QEMU without the ceiling.
A burstable VM keeps the allowance it was admitted with until it next grows, so
changing this setting does not change its limits or its reservation.

`host_memory_reserve_mb` holds back physical host RAM for the kernel, agent,
daemons, and emergency reclaim. It defaults to 1024 MiB; zero disables this
reserve and negative values are rejected. Configuration is read at startup.
Running workloads keep their grants after reserve edits, while new creates,
boots, and grows must fit the updated reserve. Resource reports expose physical,
host-reserved, workload-effective, and clamped remaining allocatable bytes.

### What the QEMU driver can be asked for

Every QEMU placement is a libvirt domain. Disk hot-plug, online resize,
checkpoints, guest IP reporting and balloon statistics all work. Two behaviours
are worth knowing, both following from the domain's definition — rather than the
VM's spec — being what libvirt starts when the VM boots:

- **A VM's hot-plug slots and size ceilings are set at create time, and a
  restart is what widens them.** Each domain reserves four empty PCIe root ports
  for later disk hot-plug, plus whatever virtio-mem headroom and vCPU maximum the
  VM's size range asked for. Attaching a fifth volume to a *running* VM fails
  with libvirt's "No more available PCI slots", and growing one past the maximum
  memory or vCPU count it was created with cannot take effect while it runs.
  **Stop and start the VM**: the agent rewrites the domain definition on the way
  up, giving it four fresh spare ports and the headroom its current size range
  asks for. Attaching a volume while the VM is stopped works too.

  One case a restart cannot fix: a VM with so many disks and NICs of its own
  that the root complex is full at create time gets fewer than four spares —
  possibly none — for good. The agent logs that when it creates such a VM.
- **Running vCPU shrink is rejected.** Guest vCPU unplug support is unreliable,
  and a config-only write would leave the live domain at its old count while the
  API claimed convergence. Stop the VM, resize it, and start it again. A memory
  resize on a VM with no memory headroom remains config-only and lands when the
  VM is next started. While stopped, a vCPU shrink converges only after the
  persistent libvirt definition has changed, so the following start uses the
  requested count.

Three host packages change what a node can be asked to run rather than how it
runs: `ovmf` (the signed EDK2 firmware Secure Boot needs), `swtpm` (which
backs guest TPM 2.0 devices — libvirt starts and supervises it per domain, so
the agent never launches it itself), and `ceph-common` (the `rbd` client and
krbd map/unmap frontend for external Ceph pools). `ceph-common` runs no Ceph
daemon on the agent. Without them the node stays registered and
useful, it simply never receives a placement that requires those features —
see [Windows Guests](../guide/windows-guests.md).

Note that **libvirtd caches host capabilities**: installing `swtpm` under a
running daemon does not make the node TPM-capable until libvirtd restarts
(`systemctl restart virtqemud.socket virtqemud`, or `libvirtd` on a monolithic
install). The agent asks `virsh domcapabilities` for an emulated TPM backend
rather than looking for the binary, so the restart is what it is waiting on.

`ovmf` matters for a second reason: it installs the CODE/VARS pair the agent
names in every UEFI domain it defines. The agent resolves that pair itself
rather than asking libvirt to autoselect one — autoselection cannot produce the
qcow2 variable store VM checkpoints require on a host whose firmware descriptors
declare a raw template, which is every Debian and Ubuntu host. A node whose EDK2
build lives somewhere the agent does not look for it falls back to
autoselection and says so in its log; point `firmware_code_path` and
`firmware_vars_template` at the right files to take the fallback out of play.

### Live migration between hosts

A running QEMU VM can be moved to another host of its site when all its volumes
are in a Ceph pool. The two agents talk to each other directly:

- Allow **TCP 16510** between the hypervisors of a site, on the network that
  carries the overlay. An agent listens there only while a VM is on its way to
  it, and accepts only the one agent the control plane named, over mTLS.
- `live_migration_endpoint = "host:port"` sets the address other agents dial.
  It defaults to the OVN encapsulation IP and port 16510.
- `live_migration = false` takes a host out of consideration. It is on by
  default.
- Both hosts need a CPU from the same vendor, and the target has to offer the
  VM's [CPU type](../guide/cpu-types.md). A VM of type `host` needs the same CPU model.

Move a VM from its page, or with `strato vm migrate <vm> [--to <agent>]`. The
role `operator` allows it (`vm:migrate`); naming a target also takes
`agent:read` on it. `strato vm migrations <vm>` lists the moves of a VM.

If the target host dies while the VM's memory is still being copied, the move
fails after about 15 seconds and the VM continues on its host. Its disks can
stall for that long.

**If the target host dies during the hand-over**, the guest stays paused on the
source, and the move stays in `cancelling`, until the target answers. Bring the
target's agent back if you can. If the host is powered off for good, someone
with `agent:manage` on it can end the wait:

```bash
strato vm cancel-migration <vm> <migration> --target-is-gone
```

::: danger
Only do this when you are certain that the host is off. If it still runs the
guest, two copies write to the same disks and corrupt them.
:::

## mTLS (SPIFFE/SPIRE)

Agents present an X.509 SVID from SPIRE as the mTLS client certificate to the
Envoy listener in front of the control plane. SVIDs are short-lived and rotate
automatically, so no long-lived agent credential exists on the host. The agent
side is the `[spiffe]` section of `agent/config.toml.example`.

Verification is mutual. The agent pins the control plane's SPIFFE ID and
refuses a server with any other identity, even one whose certificate chains to
the trust bundle. The pinned ID defaults to
`spiffe://<trust_domain>/control-plane`, which both `deploy/compose` and the
Helm chart provision for the control plane's Envoy. A deployment that issues
the control plane a different SVID must set `control_plane_spiffe_id` in the
agent's `[spiffe]` block, or agents refuse to connect.

### What enrollment provisions

Enrollment needs the control plane to reach the SPIRE server's registration API
(`SPIRE_ENABLED=true` and `SPIRE_SERVER_API_ADDRESS`); without it,
`POST /api/agent-enrollments` fails. Compose and the Helm chart set this up.

Creating an enrollment creates a **workload registration entry** that entitles
the node's `strato-agent` to `spiffe://<trust-domain>/agent/<name>`. Its
selectors come from `SPIRE_AGENT_SELECTORS` (default `unix:uid:0`).

The bootstrap command then runs
[`deploy/agent/install.sh`](https://github.com/samcat116/strato/blob/main/deploy/agent/install.sh),
which exchanges the enrollment token for the node's configuration and a
one-time join token, writes the `spire-agent` config, waits for the Workload
API socket, and starts the agent.

Revoking an enrollment that was not yet used removes the SPIRE entries, as does
deregistering an agent. Both fail closed when the SPIRE server is unreachable,
so a removed node can never keep renewing SVIDs. A deployment that manages
SPIRE entries itself can acknowledge that with `?skipSpireDeprovision=true`.

Before choosing **Remove Agent**, move or delete the host's VMs, sandboxes
and volumes. If a host is permanently lost and a local disk is waiting for
deletion, follow the [disconnected agent runbook](./observability.md#agent-disconnected-too-long)
before removing the agent.

![The Remove Agent dialog reminds operators to evacuate workloads before revoking the host identity.](./remove-agent.png)

### Host telemetry (Alloy)

The installer also sets up host telemetry (skip with `--no-telemetry`):

- **Grafana Alloy** (`strato-alloy.service`) collects node metrics
  (node_exporter set) and the `strato-agent`/`spire-agent` journals, and
  pushes them to the control plane's Envoy mTLS listener —
  `/ingest/metrics` lands in Prometheus, `/ingest/logs` in Loki (see
  `deploy/compose`).
- **spiffe-helper** (`spiffe-helper.service`) materializes the node's
  SVID as PEM files under `/var/lib/strato/alloy/certs/` for Alloy's
  `tls_config`; Alloy re-reads them on every TLS handshake, so SVID
  rotation needs no reloads.

The client credential is the node's own SPIFFE identity
(`spiffe://<trust-domain>/agent/<name>`) — Envoy only accepts telemetry
writes from `agent/` identities. `/etc/strato/alloy/config.alloy` is written once, and
re-runs keep your edits; they only add the receiver for the agent's metrics,
described next, when the file lacks it.

An Alloy that you already run on the host isn't touched. Strato's has its own
service, binary (`/usr/local/lib/strato/alloy`), config, data and port
(`127.0.0.1:12346`). If yours also listens on `127.0.0.1:4318`, the agent's own
metrics go to whichever started first, so change the port in one of the two.

Earlier installers used `alloy.service` and `/etc/alloy`, the names of Grafana's
package. Run the installer again to move such a host over: it takes its config and
data along, and gives `alloy.service` back.

#### Agent metrics

The agent also measures its own work: how long reconciling, libvirt, Firecracker
and network calls and image downloads take, and how often they fail. The
[metric catalog](observability.md#agent-work) lists them. It sends them over
OTLP/HTTP to Alloy on the same host, which passes them on with the host metrics.

A new installation needs no setup: the installer adds an OTLP receiver on
`127.0.0.1:4318` to `config.alloy`, and points the agent at it in
`/etc/systemd/system/strato-agent.service.d/50-telemetry.conf`.

If a `config.alloy` that the installer wrote lacks the receiver, re-run the
installer. It adds the receiver and keeps the previous version as
`config.alloy.before-agent-metrics`. To keep the metrics off, leave the
receiver in the file commented out: the installer doesn't touch a file that
mentions an `otelcol` component.

A `config.alloy` of your own needs this by hand, with `forward_to` naming your
`prometheus.remote_write`. Then re-run the installer, which finds the receiver
and points the agent at it:

```text
otelcol.receiver.otlp "strato_agent" {
  http {
    endpoint = "127.0.0.1:4318"
  }

  output {
    metrics = [otelcol.exporter.prometheus.strato_agent.input]
  }
}

otelcol.exporter.prometheus "strato_agent" {
  include_scope_labels = false
  forward_to           = [prometheus.remote_write.strato.receiver]
}
```

To send the metrics to another OTLP/HTTP receiver, or from a host without Alloy,
name it in the agent's configuration and restart the agent:

```toml
[telemetry]
otlp_endpoint = "http://collector.example.com:4318"
# metrics = false
```

The environment variable is `TELEMETRY_OTLP_ENDPOINT`, which the installer
uses. When both are set, the variable wins. With neither, the agent sends
nothing. An agent refuses to start on a config section it doesn't know, so
remove `[telemetry]` before you install a version that lacks it.

#### Agent traces

The agent can also trace its work on each request, as a part of the
[request's trace](observability.md#into-the-agent) in the control plane. This is
off by default, because Strato includes nothing that stores traces. Turn it on by
naming an OTLP/HTTP receiver, and restart the agent:

```toml
[telemetry]
traces_endpoint = "http://tempo.example.com:4318"
```

The environment variable is `TELEMETRY_TRACES_ENDPOINT`. The Alloy that the
installer sets up is no such receiver: it takes only metrics, and the control
plane has no ingest route for traces. The receiver has to be reachable from the
host. Spans name workloads by ID and carry no credentials, but the agent doesn't
authenticate to the receiver, so use one on the same host or on a trusted network.

### Control-plane settings

| Variable | Meaning | Default |
| --- | --- | --- |
| `SPIRE_SERVER_API_ADDRESS` | SPIRE server registration API (`unix:///path`, a loopback `host:port` bridge, or — with `SPIFFE_ENDPOINT_SOCKET` — the server's TLS `host:port` endpoint) | unset (provisioning off) |
| `SPIFFE_ENDPOINT_SOCKET` | SPIFFE Workload API socket of a node-local SPIRE agent. When set and the API address is TCP, the control plane authenticates to the SPIRE server with mTLS using its own SVID (whose entry must carry `admin = true`) — the only way to reach the admin API across a network. The Helm chart sets this up automatically. | unset (plaintext) |
| `SPIRE_SERVER_PUBLIC_ADDRESS` | Address nodes dial for attestation | `EXTERNAL_HOSTNAME:8085` (compose); the Helm chart sets `spire.<host>:443` when `gateway.enabled` |
| `SPIRE_AGENT_SELECTORS` | Comma-separated workload selectors | `unix:uid:0` |
| `SPIRE_SVID_TTL` | X.509 SVID TTL for agent entries (seconds) | `3600` |
| `SPIFFE_JWT_SVID_AUTH_ENABLED` | Accept **JWT-SVIDs** as bearer credentials on the HTTP API, for registered service accounts and workloads. Needs `SPIRE_ENABLED` and `SPIRE_SERVER_API_ADDRESS` — the trust domain's JWT authorities come from the SPIRE server's bundle API. See [IAM](../architecture/iam.md). | `false` |
| `SPIFFE_JWT_AUDIENCE` | Audience a JWT-SVID must name to be accepted here. A token minted for any other relying party is rejected. | `spiffe://<trust-domain>/control-plane` |
| `SPIFFE_JWT_ISSUER` | What JWT-SVIDs name as their issuer. The control plane publishes the public keys there, for [services that take the tokens](./guest-identity.md#let-other-services-take-a-vm-s-token). SPIRE's `jwt_issuer` must be the same. Compose and the Helm chart set both. | unset (keys not published) |
| `SPIFFE_JWT_BUNDLE_REFRESH_INTERVAL` | How long the JWT authorities are cached (seconds) before the next request re-fetches them — there is no background refresh. Rotation is also picked up on demand when a token names an unknown key. | `300` |
| `GUEST_IDENTITY_AUDIENCES` | Comma-separated relying-party audiences (at most 255 characters each and small enough to fit the 2 KiB metadata endpoint after percent encoding) for which a hosting agent may mint a VM JWT-SVID through `POST /agent/vms/{vmID}/jwt-svid`. Invalid entries fail control-plane startup. Empty disables guest issuance. | empty (issuance off) |
| `GUEST_IDENTITY_JWT_TTL` | Default guest JWT-SVID lifetime in seconds when the agent does not request one. | `300` |
| `GUEST_IDENTITY_JWT_MAX_TTL` | Maximum guest JWT-SVID lifetime in seconds; larger requests are clamped to this value. The guest-facing `/strato/v1/identity` endpoint applies its own tighter 900-second ceiling and requests 300 seconds by default. | `3600` |
| `KEY_SERVICE_ADDRESS`, `KEY_SERVICE_SECRET`, `KEY_SERVICE_CA_CERT_PATH` | The [key service](./key-service.md) that signs guest certificates. Compose and the Helm chart set these. | unset (certificates can't be turned on) |
| `GUEST_CERTIFICATE_TTL` | Lifetime of a VM's certificate in seconds, 300 to 86400. Hosts renew at half of it. | `3600` |
| `GUEST_SANDBOX_CERTIFICATE_TTL` | The same for a sandbox. Shorter, because a checkpoint can't be forked until the certificates in its memory have expired. | `900` |
| `SANDBOX_FILE_TRANSFER_MAX_BYTES` | Largest upload to or download from a sandbox in one [file transfer](../architecture/sandboxes.md#file-transfer), in bytes. A proxy in front of the control plane may have its own limit. | `2147483648` |

### Connectivity (remote nodes)

Agents only dial **out** to the control plane, so a hypervisor behind a home or
ISP network needs no inbound port, but the control plane must be reachable from
it. The one exception is between the hypervisors of a site: see
[Live migration](#live-migration-between-hosts).

- **Compose** (`deploy/compose`) publishes distinct ports on the host: the web
  UI/API, the Envoy mTLS listener (`:8443`), and the SPIRE node API (`:8085`).
  Each must be reachable from the hypervisor.
- **Kubernetes (Helm chart, `gateway.enabled`)** puts all three on one
  LoadBalancer on **:443**, routed by SNI: a node connects to
  `wss://agents.<host>/agent/ws` and attests against `spire.<host>:443`, so it
  needs outbound 443 only. See
  [Kubernetes deployment](./kubernetes.md#production-configuration).
