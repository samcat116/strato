# Deploying Agents

This guide covers the Linux bootstrap installer. For the native macOS backend,
see [local development](../development/local-development.md#macos-native-agent).

Agents run on Linux hypervisor hosts and execute VMs as **libvirt domains**
under QEMU/KVM, with Firecracker as an optional second backend. They connect out
to the control plane over WebSocket — no inbound ports needed on the hypervisor.

**libvirtd (`qemu:///system`) is a hard requirement**, and it must be **version
11.5 or newer** — see [Host requirements](#host-requirements). A node that
cannot reach it, or runs an older one, stops advertising QEMU and receives no VM
placements. Ubuntu 24.04 ships libvirt 10.0.0 and is *not* a supported
hypervisor host. Why libvirt rather than launching QEMU directly, and what that
costs, is [ADR 0005](../adr/0005-agent-drives-libvirt-not-qemu.md).

Agents authenticate **only** by SPIFFE/SPIRE-issued X.509 SVID over mTLS.
Every node is enrolled through the control plane, which provisions its
identity in SPIRE; there is no token or password join, and an unattested
host cannot connect at all. Enrolling requires the control plane to be
configured for SPIRE (see [Enrolling a node](#enrolling-a-node)).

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

Firecracker hosts additionally require Linux kernel 5.3 or newer. Process
supervision requires `pidfd_open` and
`pidfd_send_signal`. A custom service sandbox must allow both system calls.
The agent checks them on every registration and does not advertise Firecracker
or sandbox capability when the kernel or service policy blocks them.

**Why 11.5.** VM checkpoints are internal snapshots of a running domain, and
libvirt could not take those of a UEFI guest at all before 10.9. 10.10 fixed
revert and inactive-delete not accounting for the qcow2 NVRAM varstore, and
11.2–11.3 carry a regression that breaks reverting to an internal snapshot;
11.5 is the first release clear of all of it. An older libvirt would leave a
node that looks healthy but fails every checkpoint, so both the installer's
preflight and the agent's own check the version and say so up front. The agent's
check is **gating**: a node below the floor reports `.qemu` as unavailable
rather than accepting VMs it cannot fully serve.

**Ceph QEMU requires 11.6.** The 11.5 floor remains sufficient for QEMU VMs
backed by local disks. A project-scoped RBD namespace is encoded as
`pool/namespace/image`, which libvirt supports from 11.6, so an agent with a
reachable 11.5 daemon does not advertise Ceph-volume placement. A
Firecracker/krbd-only agent may advertise Ceph without libvirt; krbd maps the
same namespaced image directly and does not pass through libvirt.

**libvirt configuration.** The agent owns every path under `/var/lib/strato`,
and libvirt's QEMU driver would otherwise run QEMU as `libvirt-qemu:kvm` and
chown each domain's disks to it. The fix is *not* to switch labeling off —
`security_driver = "none"`, `dynamic_ownership = 0` and `<seclabel
type='none'/>` also stop libvirt preparing its **own** runtime artifacts (the
swtpm control socket under `/run/libvirt`) for the QEMU uid, which fails the
domain start outright. Instead the DAC driver keeps running and its target uid
becomes the agent's, so relabeling is a no-op on files the agent already owns.
The installer writes exactly three keys into `/etc/libvirt/qemu.conf`,
idempotently, leaving the rest of the file alone:

```ini
user = "root"
group = "root"
dynamic_ownership = 1
```

AppArmor stays **enabled**. If a denial ever appears, fix the profile rather
than disabling the security driver. The installer adds one rule of its own to
`/etc/apparmor.d/local/abstractions/libvirt-qemu`, without which no VM can start
from a Ceph volume. On a host set up before that, run the installer again or add
the line yourself:

```
/var/lib/strato/ceph/*/*/ceph.conf r,
```

Pass `--no-libvirt-config` to leave both files to your configuration management
— the flag governs the files only; the socket unit is still enabled and the
agent's account still gets its access.

**libvirt's `default` network is turned off.** `libvirt-daemon-system` defines
and autostarts a NAT network on Debian/Ubuntu: `virbr0`, a dnsmasq bound to
`192.168.122.1:53`, and NAT rules. Strato never uses it — the agent does its own
IPAM and TAP management — so on an OVN node it is an unrequested bridge, resolver
and ruleset next to OVS. The installer disables its autostart and tears it down,
skipping the teardown (with a warning) if the host has running domains that might
be attached to it.

**Service account.** The agent runs as **root**, and the values above follow
from that: the default storage, config, and SPIRE paths are root-owned, the
workload selector the control plane provisions is `unix:uid:0`, and the agent
manages TAP devices, netlink, and `ovs-vsctl`. Root reaches libvirt's socket
with no extra grant. To run it unprivileged (see [Privileges](#privileges)),
set `user`/`group` in `qemu.conf` to that account and add it to the `libvirt`
and `kvm` groups; the installer does that for you if you change `AGENT_USER`
at the top of the script.

**Service ordering.** `strato-agent.service` is ordered `After=` and `Wants=`
the libvirt socket unit — `virtqemud.socket` on a modular install,
`libvirtd.socket` on a monolithic one, whichever the host has — so a reboot
cannot race the agent ahead of the daemon it drives VMs through. `Wants`, not
`Requires`: a libvirt that fails to start should leave the agent up and
reporting the problem rather than dead alongside it. On an SDN host
`frr.service` starts before both `spire-agent.service` and the agent, because the
host's routes may come from FRR. Neither waits for its sessions: a host that FRR
can't connect keeps retrying.

**FRR.** The installer turns on `bgpd`, `bfdd` and `vrrpd` in
`/etc/frr/daemons` and starts FRR on every SDN host, so that a site can become a
BGP or peered site without a restart of FRR. Until then FRR has nothing to do. Its BFD
daemon does listen on UDP ports 3784, 4784 and 7784 on every address, so block
those where a host faces a network you don't trust. If `/etc/frr/frr.conf` has a
config that Strato didn't write, the installer says so and leaves both files
alone; the same goes for `manage = false` under `[frr]` in the agent's config. To
add FRR to a host set up before this, run the installer again.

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

::: warning
This also holds back the security updates of Open vSwitch, OVN and FRR. Install
them yourself, one host at a time and at a moment when a short network
interruption is fine:

```bash
sudo apt-get update
sudo apt-get install --only-upgrade \
  openvswitch-switch openvswitch-common ovn-host ovn-common frr frr-pythontools
sudo systemctl restart frr   # its package leaves the old version running
```

Restarting FRR closes this host's BGP sessions for a moment. After other updates,
`sudo needrestart -r l` lists what still runs with old libraries.
:::

To add both files to a host set up before this, run the installer again.

## Enrolling a node

Enrollment is one API call — or **Agents → Add Agent** in the web UI:

```bash
curl -X POST https://strato.example.com/api/agent-enrollments \
  -H 'Authorization: Bearer <api-key>' -H 'Content-Type: application/json' \
  -d '{"agentName": "hv-01", "organizationId": "<uuid>", "siteId": "<uuid>"}'
```

The control plane prepares the node's **workload registration entry** in SPIRE
and returns a `bootstrapCommand`: a single copy-paste line containing one
short-lived enrollment token. The host exchanges that token for every
server-selected value and a fresh one-time SPIRE join token.

- `GET /api/agent-enrollments` lists enrollments; `DELETE
  /api/agent-enrollments/:id` revokes one, removing its SPIRE entries.
- Every enrollment names the organization (or folder) whose
  dedicated capacity the agent becomes, via
  `organizationId`/`organizationalUnitId`; an enrollment with no
  organization is rejected. `siteId` is also required — it places the node
  in a [site](../architecture/networking.md) (availability zone) so its
  networking has a single owning OVN deployment. Every organization is
  created with a default site (`<org> Default Site`), so one always exists to
  choose; create additional sites to split capacity across availability zones.
- Each site has one **network controller**: the single agent that authors
  the site's shared OVN topology (switches, routers, NAT). The first
  OVN-capable node to join a site with no controller is designated
  automatically, so a single-node site needs no extra step. If a site's
  members are all user-mode (SLIRP) nodes, or an operator has cleared the
  designation, the site reconciles **no** networks until one is set — the
  Sites page flags it, and `PUT /api/sites/:id` with
  `{"networkControllerAgentId": "<agentId>"}` designates one. VM placement,
  VM start and site-pinned network creation refuse loudly in that state
  rather than accepting work that would never converge.
- The enrollment token is shown **once** and stored only as a hash. Its first
  successful exchange atomically consumes it before minting one SPIRE join
  token, so a replay cannot create a second node credential. The installer
  caches that winning bundle in root-only state so the same host can resume a
  partial install without asking the control plane for another credential.
- Enrollment fails if the control plane has no SPIRE server configured.
  There is no fallback: see [mTLS (SPIFFE/SPIRE)](#mtls-spiffe-spire) for
  the required settings.
- Enrollments created before the one-token flow are not silently converted:
  the control plane never stored enough secret material to reconstruct a
  bootstrap bearer. A previously copied long command remains usable until its
  original expiry; otherwise revoke and recreate the enrollment.

The installer doesn't change the host's own network. If the host has only one
network card, see [Hosts with one network card](single-nic-ovn.md) afterward.

## One-command install

The `bootstrapCommand` from the enrollment above has one input:

```bash
curl -fsSL https://strato.example.com/api/agent-enrollments/install \
  | sudo bash -s -- 'enroll_v1_...'
```

The first exchange stores the winning bootstrap bundle at
`/var/lib/strato/enrollment-bootstrap-v1` with mode `0600`. Rerunning the same
command on that host reuses the original SPIRE join token; another host cannot
use the consumed bearer and needs a newly created enrollment.

The wrapper binds the command to the control-plane web origin, downloads the
versioned installer, tells it to install the agent version that the control plane
expects, and exchanges the opaque token for the agent name,
WebSocket endpoint, SPIRE address, trust domain, control-plane SPIFFE ID, and
one-time SPIRE join token. The host no longer supplies or derives those values.

On a fresh Linux host with nothing installed, it downloads the `strato-agent`
and `spire-agent` binaries, installs the host dependencies (QEMU and libvirtd,
the client-only `ceph-common` RBD tools, swtpm for guest TPMs, and OVN/OVS for
SDN networking), configures
`/etc/libvirt/qemu.conf` for the agent's account and enables the libvirt socket,
attests the node to SPIRE with the join token, writes `/etc/strato/config.toml`,
brings up host telemetry, and enables `strato-agent.service` so the node
survives reboots. It detects the host OS/arch, verifies download checksums, and
runs a host preflight, which reports a libvirt older than 11.5 as a `[MISS]`
rather than leaving checkpoints to fail later. The preflight is a summary, not a
gate: the install completes either way, so read its output.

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
- `--enable-guest-identity` — leave this off. It opts the node into an experiment
  with SPIRE delegated identity, which only `strato-agent spiffe-delegated-probe`
  uses, and grants strato-agent access to every SVID in the node's SPIRE cache.
  [Certificates for VMs and sandboxes](/deployment/guest-identity) don't need it.
- `--no-telemetry` — skip the host telemetry stack
- `--ceph-cluster` — also install what the host needs to run a part of the site's
  [Ceph cluster](/deployment/ceph): cephadm, Podman, LVM2, chrony and an SSH server
- `--uplink-link`, `--uplink-loopback`, `--uplink-loopback6` and
  `--uplink-as-number` — set up a [host with only routed links](#hosts-with-only-routed-links)

The installer checks what it can before it exchanges the token: that it runs as
root, that apt offers a new enough libvirt, and that the agent version has a build
for this host. A host it refuses can use the same command again once that is fixed.

The installer is **Linux-only**: `spire-agent`, systemd, and KVM all are, so
macOS is not a supported agent platform. No published binary for a given
Linux arch? Use the Docker image below, or build from source.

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

The installer writes `/etc/strato/config.toml` (if absent) with the control
plane URL, network mode, and the `[spiffe]` block pointing at the SPIRE
Workload API socket, and pins the enrolled name on the service's command
line with `--agent-id`. The agent keeps **no credential state on disk**: its
identity is the short-lived SVID it fetches from SPIRE on every start.

Restarts, reboots, and control-plane restarts therefore all just work with
no bookkeeping. If the node's SPIRE identity is revoked (the enrollment was
deleted, or the agent was deregistered), the connection is refused and the
agent exits with instructions rather than retrying forever; enroll the node
again to re-provision it.

### Privileges

The default storage, config, and SPIRE paths (`/var/lib/strato`,
`/etc/strato`, `/etc/spire`) are root-owned, and the default workload
selector is `unix:uid:0`, so run the agent as root. To run unprivileged,
pass `--config-file` and `--vm-storage-dir` pointing at writable locations
and set `SPIRE_AGENT_SELECTORS` on the control plane to match the uid you
use.

## Release binaries and the agent manifest

Every tagged release publishes one **combined** binary tarball per supported
platform, each with a `.sha256` sidecar the installer (and the agent update
flow) verifies before use:

| Asset | Platform |
| --- | --- |
| `strato-linux-x86_64.tar.gz` | Linux x86_64 (static Swift stdlib — no toolchain needed on the host) |
| `strato-linux-arm64.tar.gz` | Linux arm64/aarch64 (static Swift stdlib) |
| `strato-macos-arm64.tar.gz` | macOS Apple Silicon (dev/test) |

Each tarball contains `strato-control-plane`, `strato-agent`, and the `strato`
CLI. There is deliberately **no separate agent-only asset**: every consumer
extracts just the `strato-agent` member (`install.sh` and the agent self-update
flow both do a single-member `tar -xzf ... strato-agent`), and one asset per
platform keeps the release matrix and checksum handling simple. If download
size ever matters for large fleets, a lean per-arch agent asset can be added
later without breaking consumers — the manifest below names assets explicitly
rather than by convention.

The CLI is the one exception, because it installs onto laptops rather than
nodes: alongside each bundle, a release also publishes
`strato-cli-<os>-<arch>.tar.gz` (`strato-cli-linux-x86_64`,
`strato-cli-linux-arm64`, `strato-cli-macos-arm64`) with its own `.sha256`
sidecar. Each contains exactly one file — the same stripped `strato` binary as
the bundle — so a Homebrew or `curl | sh` install does not also drop a Vapor
server and a hypervisor node agent on a workstation. These assets are **not**
in `agent-manifest.json` and are never served as an agent update: the manifest
selects assets with `^strato-(linux|macos)-(x86_64|arm64)\.tar\.gz$`, whose
os alternation is anchored right after `strato-`. The release workflow asserts
that selection twice before publishing — against a fixture of asset names, and
against the live release, where any `strato-*.tar.gz` the pattern did not pick
up (other than the CLI and source archives) fails the job rather than going
quietly missing from the manifest.

Those three CLI assets are what the Homebrew tap
([`stratocloud/homebrew-strato`](https://github.com/stratocloud/homebrew-strato))
installs. A stable tag rewrites its formula automatically — the release
workflow renders `.github/homebrew/strato.rb.tmpl` with the tag's URLs and the
checksums from the sidecars, and pushes it to the tap. Prereleases are skipped,
so `brew install` never hands anyone an `-rc`.

All three binaries are **stripped** before packaging — debug symbols were most
of the download. That means a crash on a node yields addresses rather than
function names if you enable the Swift backtracer (`SWIFT_BACKTRACE=enable=yes`
in the unit). Build from the release's `gitSHA` — which `strato-agent
--version` and `agent-manifest.json` both report — to read the code that
crashed; mapping those addresses back onto a rebuild needs debug artifacts,
which releases do not publish today. The published container images are not
stripped, so the same crash under `docker compose` still symbolicates.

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

The control plane uses this to discover the newest agent version and the
per-platform download URL + checksum to hand an agent when instructing it to
update. `agentBinaryPath` is the tarball member to extract, so a future
asset-shape change is just a manifest change.

Air-gapped deployments are an open question: the control plane may need to
proxy or mirror release assets rather than hand agents `github.com` URLs. The
manifest's URLs are absolute, so a mirror can serve a rewritten
`agent-manifest.json` pointing at itself without any agent-side changes.

## Running in Docker (Linux)

The agent image is published from the `main` branch as
`ghcr.io/samcat116/strato-agent:main` (moving) and `main-<sha>` (immutable),
linux/amd64 only — the same convention as the control-plane and frontend
images used by the compose deployment. On other architectures, build the
image from source (`docker build -f agent/Dockerfile .` at the repo root).

The container needs a SPIFFE identity, which it gets from a `spire-agent`
running on the **host**: mount its Workload API socket in and point the
`[spiffe]` block of `/etc/strato/config.toml` at the mounted path. Enroll the
node and run the install script with `--no-systemd --no-deps` first (or run
`spire-agent` yourself) so the socket exists.

```bash
docker run -d --name strato-agent --restart unless-stopped \
  --user root --device /dev/kvm \
  -v /var/lib/strato:/var/lib/strato \
  -v /etc/strato:/etc/strato \
  -v /var/run/spire/sockets:/var/run/spire/sockets:ro \
  ghcr.io/samcat116/strato-agent:main \
  run --config-file /etc/strato/config.toml
```

`--user root` is required: the image runs as the non-root `strato` user by
default, but the root-owned `/var/lib/strato` and `/etc/strato` paths — and
the default `unix:uid:0` workload selector — need root.

The image has no libvirtd of its own, so a containerized agent drives the
**host's**: install and configure libvirt on the host as
[above](#host-requirements) (the install script's `--no-systemd` run does it)
and mount its socket directory in with `-v /run/libvirt:/run/libvirt`. Without
that the agent starts and registers, and its preflight reports libvirt as
unreachable.

The `/var/lib/strato` mount persists both VM disks and the agent's state, so
`docker restart strato-agent` reconnects with no further setup. With
`--restart unless-stopped`, a revoked identity exits the container and
Docker's backoff keeps it from hammering the control plane.

## Running as a systemd service (Linux)

The [install script](#one-command-install) writes and enables this unit for
you. Write it by hand only if you installed the binary some other way. The
agent must not start before `spire-agent`, since its mTLS credential comes
from the Workload API, nor before libvirtd, which it manages VMs through
(`virtqemud.socket` on a modular libvirt install, `libvirtd.socket` on a
monolithic one — use whichever your host has):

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

`KillMode=process` is required, not optional. QEMU and Firecracker run as
children of the agent, so they share its cgroup; with systemd's default
`KillMode=control-group` every `systemctl stop`, `systemctl restart`, or
automatic `Restart=on-failure` would kill every VM on the host. VMs are
designed to outlive the agent — the agent persists a VM manifest and re-adopts
the hypervisor processes it left running when it starts back up — so the unit
must leave them alone.

Agents installed before this directive existed have units without it. Re-run
the install script, or add the two lines by hand and
`systemctl daemon-reload`; the change takes effect on the next stop, so do it
before the next restart rather than after losing a node's VMs to one.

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
other people only through a custom role that grants it, because the result gives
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
restart. The control plane resolves the artifact for the agent's OS/arch from
the release's [`agent-manifest.json`](#agent-manifestjson) (falling back to the
`strato-<os>-<arch>.tar.gz` naming convention plus `.sha256` sidecar for
releases that predate the manifest; `AGENT_UPDATE_ARTIFACT_BASE_URL` points
both at a mirror), afresh on every sync. The agent then:

1. downloads the artifact into a staging workspace next to its own binary,
2. verifies the SHA-256 checksum and extracts the `strato-agent` member,
3. runs the staged binary's `--version` as a sanity probe,
4. preserves the current binary as `strato-agent.prev`, atomically renames
   the new one over its own executable path,
5. shuts down cleanly and exits with code 75 so systemd
   (`Restart=on-failure`) starts the new binary.

The updated agent proves itself by re-registering with its new version; the
control plane logs the old→new transition and the badge clears. Watch progress
on the agent itself (`GET /api/agents/<agent-id>`, or the agent detail page):
`updateDesiredVersion` clears when it converges, `updateBlockedReason` says
why it is waiting (a containerized install, in-flight reconcile work), and
`updateFailureReason` records a terminal failure. Any failure before the final
rename (download error, checksum mismatch, failed probe) aborts with the
running binary untouched. A crash-looping update can be rolled back by hand:
`mv /usr/local/bin/strato-agent.prev /usr/local/bin/strato-agent`.

An agent updates one at a time across the fleet: a manual update and the
[auto-update rollout](/architecture/agent-updates) share one assignment field,
so neither starts while the other is in flight.

If an update can never land — a bad artifact, or a host that died mid-swap —
withdraw the assignment rather than waiting it out:

```bash
curl -X DELETE https://strato.example.com/api/agents/<agent-id>/actions/update \
  -H 'Authorization: Bearer <api-key>'
```

(or **Cancel** on the agent's auto-update card). This works while the agent is
offline, which re-issuing the update does not.

Caveats the UI confirms before assigning:

- The agent disconnects briefly and re-registers on restart.
- Running VMs keep running and are re-adopted: libvirtd owns QEMU domains and
  survives the agent, so re-adoption is a domain lookup; Firecracker VMs are
  re-adopted via their deterministic API sockets.
- Running **sandboxes are not yet re-adopted** — they keep running as orphans
  that can only be deleted afterwards. The endpoint refuses in this case
  unless `{"force": true}` is passed. That is the only refusal `force` waives:
  an agent already running the target version is refused regardless, because
  an update converges on a version and there is nothing to converge on.

Request-body overrides for air-gapped deployments or unreleased builds
(**system admin only** — an explicit artifact is arbitrary code the host will
run as the agent, so delegated org admins are limited to the release path):
`{"artifactUrl": "...", "sha256": "<hex>"}` skips artifact resolution and
hands the agent exactly that file (the URL must be reachable *from the agent
host*; a `file:///path/on/the/host` URL works for artifacts already copied
onto the node). The override defaults to the release tarball shape; add
`"artifactKind": "binary"` when the URL points at a bare `strato-agent`
executable, or `"tarballMember": "..."` for a tarball whose agent binary
lives at a different member path. Pass `"targetVersion"` alongside it whenever
the artifact's binary reports a version other than the deployment target (and
always when the deployment has no target of its own): convergence is "the agent
re-registered at this version", so a label that never shows up leaves the update
recorded as failed after its health budget.

That is also the limit of remote updates on **main-branch builds**: every main
image reports its version as `main`, so the control plane cannot tell an agent
that took the update from one that did not, and it refuses to assign an update
whose target the agent already reports. This has always been true of the
auto-update rollout; since the manual path converges the same way, it holds
there too. Update between main builds by replacing the binary on the host (or
pulling a new image), or deploy tagged releases.

Remote updates need an agent new enough to act on the desired-state field
(wire protocol v7+); older agents must be updated manually once — re-run
install.sh or replace the binary — after which remote updates work.

### Upgrading spire-agent

Updating `strato-agent` does not touch the `spire-agent` that `install.sh` put
next to it. When the control plane moves to a newer SPIRE, upgrade the server
first ([Compose](/deployment/docker-compose#upgrading-spire),
[Kubernetes](/deployment/kubernetes#upgrading-spire)), then run this on each node:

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

If `spire-agent` runs in a container or under another supervisor, change its image
or binary there instead.

### Docker / Kubernetes (managed externally)

Agents running in a container refuse remote updates with a "managed
externally" reason (reported on the agent as `updateBlockedReason`): the binary
is part of an immutable image layer, so the image is the update mechanism. Pull the new image and recreate the container
(or roll the Deployment). The refusal is automatic — the agent image carries
`STRATO_INSTALL_MODE=container`, and agents also detect standard container
fingerprints (`/.dockerenv`, container cgroups) when the marker is absent. This
install mode also marks the host SPIRE agent as externally supervised, so its
mounted Workload API result remains authoritative when systemd is unavailable
inside the container.

### Moving a site to the shared uplink switch

Since STR-436, projects with external access at a site share one OVN switch to the
provider network. A project that had external access before keeps a switch of its
own until you move it. Both layouts work on a LAN, so there is no hurry, but failover
between gateway hosts needs the shared one. At a site that is routed over BGP or
between hosts, projects move by themselves and are not checked. The site's Uplink
dialog names a project that couldn't move, and why.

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
and host admission, while tenant quota counts guest RAM only. A host without that controller logs one warning and runs QEMU
without the ceiling, matching Firecracker's graceful-degradation policy.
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
  asks for. Attaching a volume while the VM is stopped works too, and always
  did.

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
see [Windows Guests](/guide/windows-guests).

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
  VM's [CPU type](/guide/cpu-types). A VM of type `host` needs the same CPU model.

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

Agents authenticate with X.509 SVIDs issued by SPIRE, presented as the mTLS
client certificate to the Envoy listener in front of the control plane — see
the `[spiffe]` section of `agent/config.toml.example` and the SPIRE options in the
Helm chart. SVIDs are short-lived and rotate automatically, so there is no
long-lived agent credential anywhere on the host.

The verification is mutual: the agent pins the control plane's SPIFFE ID and
refuses a server presenting any other identity, even one whose certificate
validly chains to the trust bundle (every workload in the trust domain has
one of those). The pinned ID defaults to
`spiffe://<trust_domain>/control-plane`, which is what both `deploy/compose`
and the Helm chart provision for the control plane's Envoy. Deployments that
issue the control plane a different SVID must set
`control_plane_spiffe_id` in the agent's `[spiffe]` config block (or pass
`--control-plane-spiffe-id` to the install script) **before upgrading
agents**, or the agents will refuse to connect.

### What enrollment provisions

Enrollment requires the control plane to have access to the SPIRE server
registration API (`SPIRE_ENABLED=true` plus `SPIRE_SERVER_API_ADDRESS`,
e.g. `unix:///run/spire/server/api.sock` on a shared socket volume);
without it, `POST /api/agent-enrollments` fails. Creating an enrollment
prepares the durable SPIRE workload grant:

- a **workload registration entry** entitling the node's `strato-agent`
  to `spiffe://<trust-domain>/agent/<name>` (selectors configurable via
  `SPIRE_AGENT_SELECTORS`, default `unix:uid:0`).

The API response (and the UI dialog) then includes a ready-to-paste
bootstrap command carrying only a hashed-at-rest enrollment bearer. The public
wrapper downloads
[`deploy/agent/install.sh`](https://github.com/samcat116/strato/blob/main/deploy/agent/install.sh),
which exchanges that bearer for the server-owned configuration and a one-time
join token, writes the spire-agent config, waits for the Workload API socket,
starts the agent, and brings up host telemetry — one command per new
hypervisor node.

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
writes from `agent/` identities. `/etc/strato/alloy/config.alloy` is written
once, and re-runs keep your edits. They only add the receiver for the agent's
metrics, described next, to a file from an installer that didn't have it.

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

On a host installed before this existed, re-run the installer. It adds the
receiver to the `config.alloy` it wrote back then and keeps the previous version
as `config.alloy.before-agent-metrics`. To keep the metrics off, leave the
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

An agent from before this setting refuses to start on a section it doesn't know,
so remove the section before you go back to an older version. The installer uses
the `TELEMETRY_OTLP_ENDPOINT` environment variable instead, which older agents
ignore. When both are set, the variable wins. With neither, the agent sends
nothing.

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

Revoking an unredeemed enrollment also removes the SPIRE entries, as
does deregistering an agent; both operations fail closed when the SPIRE
server is unreachable — or when SPIRE authentication is enabled without
`SPIRE_SERVER_API_ADDRESS` configured — so a removed node can never keep
renewing SVIDs. Deployments that manage SPIRE entries out of band can
acknowledge with `?skipSpireDeprovision=true`.

Control-plane environment reference:

| Variable | Meaning | Default |
| --- | --- | --- |
| `SPIRE_SERVER_API_ADDRESS` | SPIRE server registration API (`unix:///path`, a loopback `host:port` bridge, or — with `SPIFFE_ENDPOINT_SOCKET` — the server's TLS `host:port` endpoint) | unset (provisioning off) |
| `SPIFFE_ENDPOINT_SOCKET` | SPIFFE Workload API socket of a node-local SPIRE agent. When set and the API address is TCP, the control plane authenticates to the SPIRE server with mTLS using its own SVID (whose entry must carry `admin = true`) — the only way to reach the admin API across a network. The Helm chart sets this up automatically. | unset (plaintext) |
| `SPIRE_SERVER_PUBLIC_ADDRESS` | Address nodes dial for attestation | `EXTERNAL_HOSTNAME:8085` (compose); the Helm chart sets `spire.<host>:443` when `gateway.enabled` |
| `SPIRE_AGENT_SELECTORS` | Comma-separated workload selectors | `unix:uid:0` |
| `SPIRE_SVID_TTL` | X.509 SVID TTL for agent entries (seconds) | `3600` |
| `SPIFFE_JWT_SVID_AUTH_ENABLED` | Accept **JWT-SVIDs** as bearer credentials on the HTTP API, for registered service accounts and workloads (issue #495). Needs `SPIRE_ENABLED` and `SPIRE_SERVER_API_ADDRESS` — the trust domain's JWT authorities come from the SPIRE server's bundle API. See [IAM](../architecture/iam.md). | `false` |
| `SPIFFE_JWT_AUDIENCE` | Audience a JWT-SVID must name to be accepted here. A token minted for any other relying party is rejected. | `spiffe://<trust-domain>/control-plane` |
| `SPIFFE_JWT_BUNDLE_REFRESH_INTERVAL` | How long the JWT authorities are cached (seconds) before the next request re-fetches them — there is no background refresh. Rotation is also picked up on demand when a token names an unknown key. | `300` |
| `GUEST_IDENTITY_AUDIENCES` | Comma-separated relying-party audiences (at most 255 characters each and small enough to fit the 2 KiB metadata endpoint after percent encoding) for which a hosting agent may mint a VM JWT-SVID through `POST /agent/vms/{vmID}/jwt-svid`. Invalid entries fail control-plane startup. Empty disables guest issuance. | empty (issuance off) |
| `GUEST_IDENTITY_JWT_TTL` | Default guest JWT-SVID lifetime in seconds when the agent does not request one. | `300` |
| `GUEST_IDENTITY_JWT_MAX_TTL` | Maximum guest JWT-SVID lifetime in seconds; larger requests are clamped to this value. The guest-facing `/strato/v1/identity` endpoint applies its own tighter 900-second ceiling and requests 300 seconds by default. | `3600` |
| `KEY_SERVICE_ADDRESS`, `KEY_SERVICE_SECRET`, `KEY_SERVICE_CA_CERT_PATH` | The [key service](/deployment/key-service) that signs guest certificates. Compose and the Helm chart set these. | unset (certificates can't be turned on) |
| `GUEST_CERTIFICATE_TTL` | Lifetime of a VM's certificate in seconds, 300 to 86400. Hosts renew at half of it. | `3600` |
| `GUEST_SANDBOX_CERTIFICATE_TTL` | The same for a sandbox. Shorter, because a checkpoint can't be forked until the certificates in its memory have expired. | `900` |
| `SANDBOX_FILE_TRANSFER_MAX_BYTES` | Largest upload to or download from a sandbox in one [file transfer](/architecture/sandboxes#file-transfer), in bytes. A proxy in front of the control plane may have its own limit. | `2147483648` |

### Connectivity (remote nodes)

Agents only ever dial **out** to the control plane, so a hypervisor behind a
home/ISP network needs no inbound ports — but the control plane must be
reachable. The one exception is between the hypervisors of a site: see
[Live migration](#live-migration-between-hosts). How the control plane's
reachability is exposed depends on the deployment:

- **Compose** (`deploy/compose`) publishes distinct ports on the host: the web
  UI/API, the Envoy mTLS listener (`:8443`), and the SPIRE node API (`:8085`).
  Each must be reachable from the hypervisor.
- **Kubernetes (Helm chart, `gateway.enabled`)** collapses all three onto a
  single LoadBalancer on **:443**, routed by SNI with Gateway API (Envoy
  Gateway): an SVID node connects to `wss://agents.<host>/agent/ws` and
  attests against `spire.<host>:443` — outbound-443-only, the friendliest
  shape for nodes behind home networks. The SNI routing table and the
  `gateway:` values live in
  [Kubernetes Deployment](/deployment/kubernetes#production-configuration).
