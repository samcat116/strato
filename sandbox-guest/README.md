# Strato sandbox guest image

The guest half of a Strato sandbox (umbrella [#410], this piece [#419]): the
artifacts an agent hosts to turn a booted Firecracker microVM into a running
container workload. Two artifacts per architecture:

- **`vmlinux-<arch>`** — a minimal maintained Linux kernel configured for
  Firecracker (virtio-mmio, virtio-vsock, ext4, serial console; no modules).
  On aarch64 this file is the arm64 `Image` format.
- **`initramfs-<arch>.cpio.gz`** — a gzipped cpio holding a single static
  binary at `/init`: [`strato-sandbox-init`](init/), the PID-1 guest init and
  vsock control agent.

A `guest.json` manifest describes them (versions, checksums, per-arch default
boot args) and, at **manifest schema v2**, what this guest build can *do*:

```json
{ "schemaVersion": 2, "version": "...", "capabilities": ["network"], "artifacts": [...] }
```

Together they install into `sandbox_guest_image_path` (default
`/var/lib/strato/sandbox/guest`); a readable schema-v2 manifest is what lights
up an agent's `sandbox_runtime` capability, and `capabilities` is what lights up
`sandbox_networking` (STR-103). The two are separate because this image is
distributed separately from the agent binary. The agent accepts exactly
manifest schema v2; an older installed guest disables the sandbox runtime with
an actionable replacement error (see `StratoAgentCore/SandboxGuestImage.swift`
and `SandboxRuntimeProbe`).

**Adding a capability**: name it in `build.sh`'s manifest *and* teach the agent
probe to read it. Never advertise one the initramfs cannot actually serve — the
list is the only evidence the host has.

The Cargo package under [`init/`](init/) also builds `strato-guest-agent`
(STR-77), the normal-service counterpart for general-purpose Linux VMs. It is
not part of this initramfs or `guest.json`; it ships in its own per-architecture
release tarball with a systemd unit (STR-80). Both executables import the same
Rust `protocol` module, so their NDJSON shapes and portable protocol tests are
one contract.

## What the init does

Booted by Firecracker with our kernel + initramfs, `strato-sandbox-init` runs
as PID 1 and:

1. mounts `/proc`, `/sys`, `/dev`;
2. reads the **config drive** (a raw block device, default `/dev/vdb`, named on
   the kernel cmdline as `strato.config=<dev>`) carrying the merged OCI process
   spec + guest params as JSON;
3. brings up `lo`, and — when the config drive carries a `network` block —
   the NIC: matched by MAC, addressed statically, given its default route and
   MTU ([STR-101]);
4. mounts the flattened container rootfs ([#418]) from its block device (default
   `/dev/vda`), writes `/etc/resolv.conf` and `/etc/hosts` into it, and
   `switch_root`s onto it, leaving that image otherwise **pristine** — the
   init is never written into it;
5. resolves the process to run by merging the image's OCI config with the
   sandbox's overrides (entrypoint/cmd/env/workdir/user);
6. execs the workload as a child (stdin `/dev/null`; stdout/stderr captured
   via pipes, mirrored byte-for-byte to the console **and** retained in a
   256 KiB ring buffer), keeping PID 1 as a forever-running reaper that routes
   every child's exit code;
7. serves the **vsock** control surface — health `ping` / `get_status`,
   interactive `exec` sessions (PTY or pipes), and `stream_logs` follow
   streams of the workload's captured stdio ([#423]).

### Config-drive schema (the host's contract — produced by [#421])

Raw JSON at the start of the config block device, NUL-padded to the device
size (no filesystem). Fields: see [`init/src/config.rs`](init/src/config.rs)
(`GuestConfig`). Shape:

```json
{
  "schema_version": 2,
  "sandbox_id": "…",
  "identity_nonce": "…",
  "rootfs": { "device": "/dev/vda", "fstype": "ext4", "readonly": false },
  "vsock_port": 1024,
  "image_config": { "Env": ["PATH=…"], "Entrypoint": ["/app"], "Cmd": ["…"],
                    "WorkingDir": "/", "User": "0:0" },
  "overrides": { "entrypoint": null, "cmd": null, "env": {"K":"V"},
                 "workdir": null, "user": null },
  "hostname": "strato-0f1e2d3c4b5a",
  "network": {
    "mac_address": "06:00:ac:10:00:05",
    "ipv4": { "address": "172.16.0.5", "prefix_length": 24, "gateway": "172.16.0.1" },
    "ipv6": { "address": "fd12:3456:789a::5", "prefix_length": 64, "gateway": "fd12:3456:789a::1" },
    "mtu": 1442,
    "nameservers": ["172.16.0.2"],
    "search_domains": ["proj.strato.internal"]
  }
}
```

`network` is absent for a sandbox with no NIC (and for warm-start templates,
which carry no network device at all); everything inside it but the addresses
is optional. `hostname` sits *beside* it rather than inside it, because a
hostname belongs to the sandbox and not to its NIC — nesting it would leave two
sandboxes of one image differing in name by NIC presence alone.

**Every document is schema v2.** Network-free drives omit `network`, but still
carry schema v2 plus a non-empty sandbox identity and nonce. The guest accepts
exactly v2. Since the guest image is distributed separately from the agent, the
host also requires a schema-v2 manifest before it advertises sandbox capacity;
an old image or checkpoint is replaced, recreated, or purged rather than read
through a compatibility path.

### Guest networking ([STR-101])

Static, not DHCP: the control plane's IPAM has already picked the address by
the time the microVM boots, so a DHCP exchange would spend a cold-start round
trip — and an extra binary in a size-optimized initramfs — rediscovering it.
OVN's DHCP responder is still programmed for the port, so an image that runs
its own client keeps working; the guest just does not depend on one.

Bring-up is hand-rolled `ioctl` plus one rtnetlink `RTM_NEWROUTE` per family
rather than a crate, for the same size reason. It is fatal on failure: the
host cannot tell a half-configured interface from a healthy one, so a sandbox
that reports `running` has to actually be on its network. The two files
written into the rootfs (`/etc/resolv.conf`, `/etc/hosts`) are best effort by
contrast — a read-only rootfs is a legitimate shape — and `/etc` is created
rather than assumed, since scratch and distroless images may not have one.

Three things are *not* gated on having a NIC, because their reasons are not
about networking: `lo` comes up for every sandbox (workloads bind `127.0.0.1`
with no NIC in sight), `/etc/hosts` is written for every sandbox (a scratch
image with no host table cannot resolve `localhost` either way), and the
hostname is set for every sandbox (it is the sandbox's name, not the NIC's).
A warm-launched sandbox gets its hostname over the `launch` control request
instead of the config drive, since its guest booted from the *template's*
drive.

Testable end to end with a hand-plugged TAP on a dev host: boot the guest with
a `network` block and a `tap` device, no OVN or control plane involved.

### Re-addressing a restored guest ([STR-104])

A guest that came out of *someone else's* checkpoint — a warm template shared
across sandboxes, or a fork of another sandbox's snapshot — holds that guest's
MAC and address in kernel memory, and the config drive staged for it is not the
one its page cache describes. So its NIC is configured over vsock instead, on
the `launch`/`reidentify` request that also delivers its identity (control
protocol v4). The host has already repointed the virtio device at this
sandbox's TAP before the guest was resumed.

The guest side is a flush-and-reapply, in an order that matters: remove the
addresses first (which takes the routes that depended on them with them), then
set the MAC with the link down — the kernel refuses `SIOCSIFHWADDR` on a
running device — then MTU, link up, addresses, routes, resolver files. The MAC
is not cosmetic: OVN's `port_security` filters on the source MAC of the frame,
so a fork that kept the source's would be up, addressed, and silently dropped
upstream. Fatal on failure like the cold path, and idempotent, because the host
retries: the device is found by the *new* MAC first (an already-applied retry),
then the previously applied one, then — with exactly one non-loopback interface
present — that one.

### vsock control protocol (v6)

Newline-delimited JSON, host connects to the guest port; one guest thread per
connection. See [`init/src/protocol.rs`](init/src/protocol.rs). `pong` carries
`control_protocol_version`, which is how a host tells a new guest from an older
init frozen inside a checkpoint — v3 added `sync_clock`, `launch` and
`reidentify`; v4 ([STR-104]) put a `network` block on the latter two; v5 is the
optional `idle-policy-v5` build; v6 (STR-170) added `set_identity_channel`. The
**first request on a connection determines its role**:

- **Control** — `{"type":"ping"}` → `{"type":"pong",…}`;
  `{"type":"get_status"}` →
  `{"type":"status","state":"running|exited","exit_code":…}` (the v1 surface,
  unchanged; the connection keeps serving requests). `pong` and `status` echo
  `sandbox_id` + `nonce` so a host can re-identify a guest after a
  snapshot/resume (phase 4, [#426]). Every response variant carries `nonce`,
  including exec and log stream records, so the host can pin a whole connection
  to one guest generation.
  `{"type":"set_identity_channel","enabled":true}` →
  `{"type":"identity_channel","nonce":…,"enabled":true}` creates the
  [SPIFFE Workload API socket](../docs/architecture/guest-identity.md#the-sandbox-channel)
  at `/run/spire/sockets/agent.sock`, and `false` removes it and ends its
  connections before the answer is sent.
- **Exec session** ([#423]) —
  `{"type":"exec","argv":[…],"env":{…},"cwd":…,"tty":…,"rows":…,"cols":…}`
  runs a command in the workload's context (its resolved env with the
  request's merged over it, its cwd unless overridden, its uid/gid). The
  guest answers `{"type":"exec_started"}` (or `{"type":"error",…}`), streams
  `{"type":"output","stream":"stdout|stderr","data":"<base64>"}` chunks, and
  accepts interleaved `{"type":"stdin","data":"<base64>"}`,
  `{"type":"stdin_eof"}`, and `{"type":"resize","rows":…,"cols":…}`. With
  `tty:true` the child gets a PTY in a new session (all output reported as
  `stdout`); otherwise three pipes in its own process group. After the child
  is reaped and output flushed the guest sends one terminal
  `{"type":"exec_exit","exit_code":N}` (signal N → `128+N`) and closes. A
  host disconnect before that SIGKILLs the exec process group.
- **Log follow stream** ([#423]) — `{"type":"stream_logs","since_seq":N}`
  replays retained workload stdio records (`seq` starts at 1, monotonic
  across streams; already-evicted records are silently skipped) and then
  follows new output forever as
  `{"type":"log","seq":…,"stream":"stdout|stderr","data":"<base64>"}` lines.

- **Port connection** (STR-318) — `{"type":"connect_port","port":3000}` connects
  to that TCP port on `127.0.0.1`, then `::1`. The guest answers
  `{"type":"port_connected","nonce":…}`, or
  `{"type":"port_unavailable","nonce":…,"reason":"refused|busy|failed","message":…}`
  and closes. After `port_connected` both directions carry chunks instead of
  lines: a big-endian `u32` length and that many bytes. A length of 0 ends the
  direction, because Firecracker's vsock cannot half-close; a connection that
  closes without it was cut off. While the server takes no data, the guest
  also sends the length 0xFFFFFFFF, without bytes, every 10 seconds: writing is
  the only way to find out that the host has closed the connection. The host
  ignores it, also after the end. Offered as `connect_port` in the `pong`'s
  `capabilities`, at most 128 at once.

### VM guest agent (STR-77)

`strato-guest-agent` attaches this protocol to an already-booted Linux VM. It
does no config-drive parsing, mounting, pivot, OCI merge, or workload log
capture. It serves `ping`, `get_status`, and `exec`; status is `running` for the
life of the service, and unsupported sandbox-only operations return `error`.

The historical `sandbox_id` response field carries `/etc/machine-id`. The
generation `nonce` is `/proc/sys/kernel/random/boot_id`: a VM reboot changes it,
while restarting only the systemd service preserves it and simply rebinds the
listener. The daemon binds AF_VSOCK port 1024 only and accepts CID 2 (the host),
never a guest network or guest-local vsock client. Exec commands run in their
own process group (or PTY session), inherit the service environment with request
overrides, default to `/`, and are killed as a group if the host disconnects.

### VM guest identity (STR-172)

`strato-guest-identity` exposes the host's per-guest SPIFFE Workload API inside a
VM at `/run/spire/sockets/agent.sock`. Set
`SPIFFE_ENDPOINT_SOCKET=unix:///run/spire/sockets/agent.sock` and any SPIFFE
client works unmodified. The daemon only forwards bytes to vsock CID 2, port
1025; see [guest identity](../docs/architecture/guest-identity.md#the-channel).
[`identity_forwarder.rs`](init/src/identity_forwarder.rs) is shared with the
sandbox init, so it uses threads and libc only.

To see what it is doing in a VM:

```sh
systemctl status strato-guest-identity.socket strato-guest-identity.service
journalctl -u strato-guest-identity
```

| Journal line | Meaning |
|---|---|
| `connected to the host identity service` | The daemon and host are compatible. Certificate problems from here on are the host's. |
| `host identity service unreachable` | The host agent is down, or too old to serve identities. |
| `host refused the identity channel: Disabled` | Identity is off for this VM. |
| `host refused the identity channel: UnsupportedVersion` | Install a newer daemon. |
| `systemd passed in no socket` | Another program owns the socket path. |

If another program, such as your own SPIRE agent, already owned that path at first
boot, the units are installed but disabled. If you add one later, disable them
yourself, because they start before it at every boot:
`systemctl disable --now strato-guest-identity.socket strato-guest-identity.service`.

## Building

Requires a Linux build host (kernel builds are Linux-only). Use the pinned
toolchain image for reproducibility:

```sh
docker build -f Dockerfile.build -t strato-sandbox-guest-build .
docker run --rm -v "$PWD:/src" -w /src strato-sandbox-guest-build \
  ./build.sh --arch x86_64,aarch64 --out /src/build/out
```

Or, on a suitably provisioned host, directly:

```sh
./build.sh --arch x86_64 --out ./build/out    # kernel + initramfs + guest.json
```

The shared portable logic (config merge, vsock protocol, resolver-file
rendering) is unit-tested on any host, including macOS/CI:

```sh
cargo test --manifest-path init/Cargo.toml
```

On Linux that command also exercises the VM agent's pipe and PTY exec sessions
through a local socket pair. Build its static binary directly with:

```sh
cargo build --release --locked --manifest-path init/Cargo.toml \
  --target x86_64-unknown-linux-musl --bin strato-guest-agent
```

Or build the exact release layout of either VM daemon, the binary with its
systemd units:

```sh
./build-vm-daemon.sh strato-guest-agent --arch x86_64
./build-vm-daemon.sh strato-guest-identity --arch x86_64
# ./build/strato-guest-identity/x86_64/
#   strato-guest-identity
#   strato-guest-identity.service
#   strato-guest-identity.socket
```

The sandbox init's Linux-only network ioctls and rtnetlink route have unit tests
too, but their real check is a namespace, which needs no microVM, no OVN, and no
control plane:

```sh
sudo ip netns add guest-test
sudo ip netns exec guest-test ip link add veth0 type veth peer name veth1
sudo ip netns exec guest-test ip link set veth0 address 06:00:ac:10:00:05
# …drive net::configure_interface with a matching config, then:
sudo ip netns exec guest-test ip -br addr; sudo ip netns exec guest-test ip route
sudo ip netns del guest-test
```

## Versioning & publishing

`guest.json` pins `version` (`<kernel>+init<crate>`) and `gitSHA`. CI
(`.github/workflows/sandbox-guest.yaml`) builds both arches on a tag, uploads
the artifacts + `.sha256` sidecars as GitHub Release assets, and publishes a
`sandbox-guest-manifest.json` (download URLs + checksums) mirroring the agent
release flow. Install onto a host with `deploy/agent/install.sh
--sandbox-guest`, which downloads the published `sandbox-guest-<arch>.tar.gz`
into the agent's `sandbox_guest_image_path` (default
`/var/lib/strato/sandbox/guest`).

The same workflow publishes `strato-guest-agent-<arch>.tar.gz` for `x86_64`
and `aarch64`, each with a `.sha256` sidecar, plus
`guest-agent-manifest.json`. The manifest records the release version and Git
SHA and maps each architecture to its asset URL, SHA-256, size, binary member,
and systemd-unit member. The unit expects the binary at
`/usr/local/bin/strato-guest-agent`. `strato-guest-identity-<arch>.tar.gz` and
`guest-identity-manifest.json` are published the same way, except that the
manifest lists both systemd units.

Publishing an artifact is not permission to mutate a tenant's VM. There is no
timer or automatic updater for either daemon: initial installation is an explicit,
tenant-visible opt-in, and later updates must be operator-triggered and audited.
Protocol versioning handles skew; the host must withhold capabilities an older
guest does not advertise rather than silently replacing software inside it.

## Kernel version

Pinned in [`kernel/LINUX_VERSION`](kernel/LINUX_VERSION) (currently the 6.1 LTS
series, matching what Firecracker's CI guest configs track). Bump the version
and its sha256 together.

[#410]: https://github.com/samcat116/strato/issues/410
[#418]: https://github.com/samcat116/strato/issues/418
[#419]: https://github.com/samcat116/strato/issues/419
[#421]: https://github.com/samcat116/strato/issues/421
[#423]: https://github.com/samcat116/strato/issues/423
[#426]: https://github.com/samcat116/strato/issues/426
[STR-101]: https://github.com/samcat116/strato/issues/846
[STR-104]: https://github.com/samcat116/strato/issues/849

### Managed VM guest configuration (STR-90 / STR-91)

The node's per-VM serial reconciliation lane sends `converge_guest_config` over
its existing host-only vsock control connection after a nonce-checked ping.
The VM daemon advertises `capabilities: ["guest_config_convergence"]` in its
v4 `pong`; the sandbox daemon does not advertise this VM-only capability. The
host requires that capability before sending intent. An older guest remains
reachable for exec/health, but guest configuration waits for an explicit guest
upgrade instead of sending an unsupported command or permanently failing the
generation.

First-boot installation is pinned to **v0.1.3**. Publish that release from a
commit containing STR-91, including both architecture tarballs and a
`guest-agent-manifest.json` advertising `guest_config_convergence`, before
deploying the wire-v70 control plane/agent. The installer rejects a manifest
missing this capability. The pin does not update existing VMs: operators must
explicitly install the compatible daemon in those guests. v0.1.2 does not
support guest configuration.

The request contains `generation` (the enclosing VM generation) and
`guest_config` (the four STR-90 arrays). The guest diffs live facts, applies only
mismatches, reads them back, and returns `guest_config_state` with `nonce` and
`observation`. The node forwards that observation as
`ObservedVMState.guestConfigObservation`; failures also use the existing VM
`lastError` / `failedGeneration` path. The control plane/API persistence and
projection of the detailed observation belong to STR-92.

Generic control frames retain their 1 MiB ceiling. The configuration request
and response use a 4 MiB ceiling, including when convergence is the first
control frame, so every valid STR-90 intent still fits after JSON escaping;
oversized or unrelated frames are rejected without changing the v64 model
contract.

Observation fields use camelCase: `generation`, `status` (`converged` or
`failed`), `error`, `packages` (`name`, nullable `version`), `files` (`path`,
nullable `sha256` and `mode`), `services` (`name`, nullable `enabled` and
`activeState`), and `sysctls` (`key`, nullable `value`). A failure can carry
partial facts; a successful observation contains all managed identities. File
contents and package-manager output never appear in diagnostics or the journal.

This surface is for Linux VMs that opted into the Strato guest agent. It runs
only while the VM's desired status is running; intent for stopped or paused VMs
is deferred until they run. Package realization selects one complete dpkg/apt
or rpm/dnf pair per pass and uses its database for observation, mutation, and
read-back. A lone query utility from the other distribution cannot change the
selected backend; incomplete pairs are unsupported.
Services manage boot enablement only, never start/stop policy. Sysctls are live
kernel values and are re-applied after reboot when a sync observes drift. File
writes atomically publish UTF-8 content and ordinary permission bits; managed
paths containing symlinks, nonregular files, or existing files exceeding the
64 KiB observation bound fail explicitly. Removed entries, empty intent, and
nil intent cease management without reversing any prior effect.

Each convergence pass has a shared 180-second budget. A package command has at
most 120 seconds; other commands have at most 10 seconds, always bounded by the
remaining pass budget. Captured command output is capped at 64 KiB; the entire
command group is killed and reaped on timeout/error. apt network retries are
zero and mirror timeouts are 30 seconds. Failed generations are terminal: an
operator submits a newer VM generation to retry after repairing the cause.

`/var/lib/strato-guest-agent/convergence.json` is an atomic, fsynced write-ahead
journal containing only the generation, intent SHA-256, state, and fixed error.
An interrupted apply becomes a visible terminal failure after service/VM/node
restart. A converged replay re-observes drift, so a restart never assumes old
facts still hold. Older generations and different intent at an unchanged
generation cannot apply. A corrupt/unreadable journal fails closed. Removing a
journal manually discards its generation and failure guard and is not a recovery
procedure; use a newer desired generation instead.

Item-level failures are explicit: optional `failedItem` contains `section`
(`packages`, `files`, `services`, or `sysctls`), `identity` (package/service
name, file path, or sysctl key), and fixed `reason` matching the top-level
`error`. It names the failed observation/apply/read-back row; other unmet rows
were not necessarily attempted. Journal, validation, or interrupted-pass errors
have no failed item. Failed-item identity and reason survive restart in the
metadata journal.
