# Sandboxes

Sandboxes are a first-class workload type (umbrella issue #410): microVMs
booted from **OCI images** on Firecracker, with their own API surface
(`/api/sandboxes`) and data model, deliberately separate from VMs so the two
can diverge over time. Where a VM is a long-lived machine you manage,
a sandbox is a fast, disposable execution environment for a container-shaped
workload — an image reference, resource sizing, and overrides for
entrypoint/cmd/env/workdir.

> **Status**: implemented end to end — the lifecycle and data model, the full
> agent runtime (OCI pull + rootfs materialization, the guest base image,
> vsock control, `FirecrackerSandboxRuntime`, jailer hardening), exec/attach
> + workload logs, snapshots (checkpoint/restore, warm start, fork,
> cross-agent mobility), and **guest networking** are all landed: a sandbox
> gets a real OVN NIC on any host that advertises the capability, placement
> refuses one that does not, and since STR-104 a networked sandbox
> checkpoints, warm-starts and forks like any other — see
> [Networked snapshots](#networked-snapshots-str-104).
> [History](#history) maps the build-out; issue numbers throughout mark which
> change delivered each piece.

## Lifecycle and data model

STR-312 suspension work is tracked in [the suspension implementation boundary](./sandbox-suspension.md).
The local checkpoint integrity foundation does not yet replace paused stop semantics.

### Workload shape

A sandbox is described by `SandboxSpec`
(`shared/Sources/StratoShared/SandboxModels.swift`), which is deliberately
*not* a `VMSpec`:

- **Image**: an OCI reference (`registry/repo:tag`) plus the manifest digest
  it resolved to. The control plane resolves the tag at sync assembly, **at
  most once per sandbox**, and persists the pin so convergence is immutable —
  a re-tagged image never changes a sandbox out from under its generation.
  Resolution is best effort: a registry that is down never blocks the sync
  (the agent then resolves the tag itself until a later sync pins it).
- **Sizing**: vCPUs and memory bytes only.
- **Process**: optional entrypoint/cmd/workdir overrides and an env map,
  merged over the image config by the guest agent.
- **Networking**: at most one NIC on a `LogicalNetwork`, reusing the VM
  `NetworkSpec` so agents realize it through the same OVN paths (#416). It
  reaches the wire only on a host that advertises the sandbox-networking
  capability, which is also a hard placement constraint — see
  [Guest networking](#guest-networking).
- **No** volumes, firmware, boot source, or hypervisor choice — sandboxes are
  Firecracker-only, with no attachable storage.

### Model and API

- `Sandbox` model (`control-plane/Sources/App/Models/Sandbox.swift`) with the
  same desired/observed generation split as VMs, plus sandbox-only fields:
  the OCI ref and resolved digest, entrypoint/cmd/env/workdir overrides,
  `ttl_seconds` (enforced by the expiry sweep — see
  [Quotas, TTL, and expiry](#quotas-ttl-and-expiry)), and the reported exit
  code (#413).
- `/api/sandboxes` (`SandboxController`): list/create/show/update/delete +
  start/stop/restart + status + operations. Mutations write the desired-state
  change plus an append-only `resource_events` row in one transaction and
  return **202 Accepted** with `{resource, targetGeneration, mutationId}`; the
  client refetches the sandbox and reads its `conditions` (ADR 0001 stage 4,
  STR-147), where `converged` and a `degraded` naming the target generation are
  mutually exclusive, so exactly one answers. A failure leaves the `conditions`
  once the sandbox settles; the operation keeps it (STR-460). Restart is expressed as a fresh desired-`running` generation (there
  is no sandbox reboot nonce — unlike a VM's, whose reboot became one in
  STR-151); the runtime (#421) interprets it agent-side.
- `sandbox` is an IAM node type of its own: the same action families as
  `virtual_machine` minus console/pause/promote, plus `exec`.
  `AuthorizationMiddleware` guards `/api/sandboxes` through the same
  route-prefix → resource-type mapping as VMs, with the sandbox action verbs
  (`start`, `stop`, `restart`, `exec`).
- Creation runs the quota admission check in the create transaction (see
  [Quotas, TTL, and expiry](#quotas-ttl-and-expiry)) and places onto an agent
  that advertised the sandbox runtime (#415; see
  [Protocol versioning and placement gating](#protocol-versioning-and-placement-gating)).
  Placement rides the same `filterEligibleAgents` pipeline and Valkey
  placement reservations as VMs; the reservation releases on the same
  triggers (send failure, the agent's observed-state reports accounting for
  the sandbox, deletion confirmation, TTL backstop).
- Sandboxes reference images by OCI ref only — they do not use the
  `Image`/`ImageArtifact` model at all.

### Riding the reconciliation loop

Sandboxes reuse the level-triggered desired-state sync rather than growing a
parallel imperative path (see [overview](./overview.md) for the loop itself):

- `DesiredStateMessage.sandboxes` carries the full authoritative set of
  `DesiredSandboxState` entries for the agent, alongside `vms` and `networks`.
  Each entry has a monotonic per-sandbox `generation` with exactly the same
  drop/replay/reorder guarantees as VMs.
- Desired status is one of `running`, `stopped`, `absent` — strictly decoded,
  like `DesiredVMStatus`, because misreading a goal is destructive.
- `ObservedStateReport.sandboxes` reports observed status, the generation the
  observation reflects, a convergence phase while work is in flight, the last
  convergence error, and — new versus VMs — the workload's **exit code**.
- **Exited is not stopped.** A sandbox's workload can end on its own, which a
  VM never does from the control plane's perspective. The observed status
  `exited` satisfies both desired `running` ("the workload should have been
  started" — it ran to completion; there is no restart policy, so the
  reconciler must not relaunch one-shot workloads forever) and desired
  `stopped` (equally not-running). Exit-code surfacing to the API and richer
  lifecycle handling landed with #423.
- Sandbox mutations create the same 202-Accepted async operation rows as VM
  mutations, via the operation machinery generalized in #412.

### Registry pull secrets and credentials on the wire

Private images need pull credentials agent-side (issue #414). Durable storage
is control-plane-only: a project stores at most one credential per registry
host under `/api/projects/:projectID/registry-credentials` (reads need
`registrycredential:read`, mutations `registrycredential:manage`), with the secret **encrypted at
rest** through the same `SecretsEncryptionService` machinery as OIDC client
secrets and never echoed back by the API.

`DesiredSandboxState` carries an optional `RegistryCredential` (registry host,
username, password/token, expiry, bearer flag) that the control plane mints
**fresh at every sync assembly**, so a long-lived desired entry never holds an
expired secret. The
control plane speaks the distribution auth flow (`DistributionRegistryClient`:
challenge probe → token endpoint → manifest; Docker Hub, GHCR, and any
distribution-spec registry): when the registry has a token service it mints a
short-lived pull-scoped **bearer token** (`bearer: true`; agents present it
directly), and only for Basic-only registries — or when the token service is
unreachable — does it fall back to sending the stored credential itself
(`bearer: false`). Agents use the credential for the pull and never persist
it. Public images work with no credential and zero configuration; sandboxes
already pinned to a digest keep converging on it even if the credential is
later deleted.

Registry calls never hold a host's sync for long, because that message also
carries every other change for the host. One assembly starts the lookups for
all of its sandboxes together and waits at most five seconds for them
(`sandboxRegistryWaitBudget`). A lookup that takes longer keeps running in the
background, and the sync goes out without its result: the tag unpinned, and the
stored credential in place of a minted token. The next sync carries the digest
and token once they are known. `SandboxRegistryLookups` shares one lookup
between sandboxes that use the same image and credential, runs at most four at
a time against a registry, and does not wait again for a minute on a registry
that used up the budget. It also reuses a digest for sandboxes that name the same
tag, with the same credential, within a minute (`tagLifetime`), so only the first
of them pays for the registry call. A sandbox created right after a tag moved can
therefore still get the image the tag named before. To get an exact image, name
its digest.

### Protocol versioning and placement gating

Sandbox sync is wire protocol **version 5** (`WireProtocol.swift`). The
change is additive — absent `sandboxes` lists decode to `[]` — but carries the
one deliberate asymmetry:

- **Placement keys on capability, not the wire.** An agent may understand the
  fields while predating the sandbox runtime (#421), and would silently ignore
  desired entries and report none back. Agents therefore advertise sandbox
  support explicitly at
  registration (`AgentRegisterMessage.sandboxCapable`), and the scheduler keys
  eligibility on that flag plus the version (#415) — never on the version
  alone. Agent-side, the flag comes from `SandboxRuntimeProbe`: the build must
  contain the runtime driver (`SandboxRuntimeProbe.runtimeBuilt` — true now
  that #421's runtime ships; a runtime-less agent would silently ignore
  desired sandboxes), Firecracker must be usable (binary + KVM, from the hypervisor
  probe, including working `pidfd_open` and `pidfd_send_signal` process
  supervision), **and** the sandbox guest base image (#419) must be present at
  `sandbox_guest_image_path` (default `/var/lib/strato/sandbox/guest`) — so
  the capability lights up exactly when a runtime-carrying agent has the
  artifacts installed on a capable host.

## Agent runtime

The agent side is all native Swift, extending the vendored
`vendor/SwiftFirecracker/` package and the agent's existing Firecracker machinery.
**firecracker-containerd was considered and rejected**: it brings a Go daemon
and a devmapper thin-pool host dependency, and fits poorly with the Swift
agent's driver registry, manifest, and reconciler. OCI pull/unpack, image
caching, and vsock guest control (#420 grew SwiftFirecracker the vsock device
support) are built natively in the agent instead.

The driver is `FirecrackerSandboxRuntime`
(`agent/Sources/StratoAgentRuntime/FirecrackerSandboxRuntime.swift`, #421), behind
the `SandboxRuntimeService` seam
(`StratoAgentCore/SandboxRuntimeProtocol.swift`), registered in the agent's
driver registry and manifest like any other backend, including orphan
adoption after agent restarts. The reconciler and manifest are generalized
over workload kinds (#417): the diff engine, generation guard, attempt cap,
and per-workload serial lanes are shared across kinds — VM items route to
hypervisor drivers, sandbox items to the `SandboxRuntimeService` seam,
populated with `FirecrackerSandboxRuntime` on capable Linux hosts (nil only
on hosts that cannot run sandboxes, which keeps the capability off there) —
and manifest entries carry a workload kind so sandbox orphans survive
restarts with their resources reserved.

### From OCI image to rootfs

`SandboxImageService` in `agent/Sources/StratoAgentCore/OCI/` (#418) turns a
`SandboxSpec` image reference into a bootable ext4 rootfs. The distribution
client mirrors the control plane's auth flow (anonymous/Basic/Bearer
challenges, plus presenting control-plane-minted bearer tokens directly),
narrows multi-platform indexes to the host's `CPUArchitecture`, verifies
every manifest and blob against its digest, and retries transient failures
the way `ImageCacheService` does. Layers (tar, tar+gzip, tar+zstd) are
flattened with OCI whiteout handling and traversal-safe unpacking, then
`mkfs.ext4 -d` builds the image sized to content plus configurable headroom,
staged and published atomically.

**Disk size.** `disk` on a create is the size in bytes of the whole root disk,
image included: 10 GiB by default, at most 1 TiB. The agent copies the cached
image for the sandbox and grows the copy with `resize2fs` before the first boot
(`SandboxRootfsDisk`). An image that needs more keeps the size it needs. The
size can't change later, and a fork has its source's. Sandboxes from before
this setting have no `disk`, and theirs is as large as their image plus the
headroom.

- An agent needs the capability `sandbox/disk-size-v1` to set a size. A create
  that names `disk` is only placed on such a host. One that doesn't gets the
  default when it is placed, or no `disk` and the image's size on an older host.
  A fork with a `disk` needs such a host as well: an older one would download
  the empty parts of an exported disk and write them out.
- The file is sparse. It takes up space on the host only as the guest writes,
  so the sum of all sandbox disks may exceed the host's storage. Placement and
  the storage quota don't count it.
- The guest doesn't tell the host which blocks it has freed, so a file deleted
  in a sandbox doesn't give space back to the host.
- The guest mounts the disk with `noinit_itable`. Without it, ext4 would write
  out all empty inode tables in the background after the first boot.
- Checkpoints and the warm cache copy and hash only what the disk occupies
  (`SparseFileDigest`). An export to object storage holds the whole disk, empty
  parts included, and is charged at that size.

Declared layer sizes use checked arithmetic before allocating disk work;
unrepresentable totals or expansion budgets are rejected rather than trapping.
Requests for the same reference share a pull. Distinct references and repository
mirrors retain independent pull credentials and errors, then share the
platform-digest-owned build and publication so they cannot compete over staging.

The cache is **content-addressed by platform manifest digest** (with
index→platform alias files so digest-pinned sandboxes hit it offline) and
evicted after each materialization: entries idle past a 7-day TTL, plus —
when `sandbox_image_cache_max_size_gb` is set — least-recently-used entries
beyond the size budget (recently used entries are grace-protected). Only
flattened images are cached (no layer-level dedup/snapshotter). Overlapping
lookups share one size/SHA-256 verification on a bounded IO queue, leaving the
cache actor available for other work. An agent hashes each image once, on the
first lookup after it starts, and again only when the file changed since
(`VerifiedFiles` compares its inode, size and change time). The warm template
cache does the same. Hashing on every lookup took about 0.35 s of a start from a
warm template. In return, damage that never went through the filesystem, such as
a failing disk's, goes unnoticed until the agent restarts. Invalidation or
eviction during verification makes that lookup a miss rather than allowing it to
serve or remove a replacement entry. The image
config's execution parameters (entrypoint/cmd/env/workdir/user) are staged as
`config.json` beside `rootfs.ext4` — the rootfs stays a pristine container
filesystem; the config travels into the guest on the config drive described
below. An image's `User` may be a name, and only the image's own `/etc/passwd`
and `/etc/group` say what it stands for, so `OCIImageUser` looks it up in the
unpacked tree and stages `uid:gid` plus the user's supplementary groups. The
rules are Docker's, and a user or group that the image doesn't have fails the
create by name. So does an account file over 4 MiB, which the agent doesn't
read. The guest therefore accepts numbers only. Host prerequisites: gzip (and
zstd for zstd layers) and e2fsprogs; sync-delivered registry credentials are
used per pull and never persisted.

### Guest image and boot

The guest base image (#419) is what turns a booted microVM into a running
container workload. It lives in
[`sandbox-guest/`](https://github.com/samcat116/strato/tree/main/sandbox-guest)
and ships two artifacts per architecture — an uncompressed Firecracker kernel
(`vmlinux-<arch>`) and a gzipped-cpio initramfs (`initramfs-<arch>.cpio.gz`)
holding a single static PID-1 init, `strato-sandbox-init`. The init applies
the OCI config (entrypoint/cmd/env/workdir), runs the workload, reaps
zombies, and reports its exit over vsock — written with the snapshot
lifecycle (drain, re-listen, re-identify) in mind from the start.

**Rootfs: initramfs + pivot onto a pristine drive.** The init boots from the
initramfs and `switch_root`s (the initramfs-correct form of `pivot_root`) onto
the flattened container rootfs (#418), which the runtime attaches as a
**separate block device** (default `/dev/vda`). The container image is never
mutated by init injection — the materialized rootfs stays a pristine container
filesystem, which was the deciding constraint. `SwiftFirecracker`'s `BootSource`
already carries an `initrd_path`, and `Drive` already supports the extra drive,
so no host-side model change was needed.

**Init language: Rust, static musl.** The init is a small fully-static binary
(no runtime deps inside the guest, fast boot) — the standard choice for a
microVM PID 1. It is isolated to the guest artifact and never linked into the
Swift agent, so it does not reintroduce the cross-language host dependency the
firecracker-containerd rejection avoided. Its portable logic (config merge,
vsock protocol) is unit-tested on any host; the Linux syscall paths are
exercised by the boot smoke test.

**Config delivery: a config drive, not vsock.** Because the v1 vsock surface is
deliberately health + exit only, the workload's launch configuration is handed
to the guest out-of-band on a tiny **read-only config block device** (default
`/dev/vdb`, named on the kernel cmdline as `strato.config=<dev>`). It carries a
single versioned JSON document (`GuestConfig`) with the rootfs mount spec, the
sandbox identity + vsock port, the OCI **image config plus the sandbox
overrides** — the guest performs the OCI merge (entrypoint/cmd/env/workdir/user,
Docker-compatible rules), so those runtime semantics live in exactly one place —
and the NIC's static L3 configuration when present (STR-101, see
[Guest networking](#guest-networking)). This keeps the
container image pristine and lets the workload launch without waiting on the
host to connect vsock. The host always stamps schema v2, including the sandbox
identity and nonce, and the guest accepts exactly schema v2. Older drives are
inventory artifacts: they must be recreated rather than partially interpreted.

Supplementary groups travel as `SupplementaryGroups` inside the image config. A
guest image older than that field ignores it and runs the workload with its
primary group alone.

**vsock control surface.** The init serves newline-delimited JSON on a guest
vsock port (default 1024). The v1 surface is health + exit only: `ping` →
`pong`, and `get_status` → the workload's lifecycle state and, once it ends,
its exit code. Those health responses echo `sandbox_id` + boot `nonce`, and
every response variant echoes the `nonce`, so the host can pin control and
stream connections to one guest generation after a snapshot/resume. The
surface has grown since:
protocol v2 added the exec and log-follow stream modes (#423 — see
[Exec, attach, and workload logs](#exec-attach-and-workload-logs)); v3 added
`sync_clock`, the warm-start `launch` request and `held`
state, the fork `reidentify` request, and a versioned `pong`; and v4 (STR-104)
put a `network` block on `launch` and `reidentify` so a guest restored from
someone else's checkpoint can be re-addressed in place. v5 is the optional
idle-policy build, and v6 (STR-170) added `set_identity_channel`, which opens
and closes the guest's
[SPIFFE Workload API socket](./guest-identity.md#the-sandbox-channel). Guests
advertise their control-protocol version and identity on every health
handshake. The host accepts v4 to v6 for create, warm start, checkpoint,
restore, and fork (see [Snapshots](#snapshots-warm-start-fork-and-mobility)).

**On-disk layout & capability gating.** The two artifacts install as a directory
at `sandbox_guest_image_path` (default `/var/lib/strato/sandbox/guest`)
alongside a `guest.json` manifest (schema version, image version, per-arch
checksums + default boot args). `StratoAgentCore/SandboxGuestImage` is the
resolver that reads that layout into concrete kernel/initramfs paths for the
host arch — the shared contract the sandbox runtime consumes so filenames are
not hard-coded at the call site. `SandboxRuntimeProbe` requires a readable,
schema-v2 manifest with its `capabilities` list before it advertises the base
`sandbox_runtime` capability; the same list drives the stronger networking
capability. The build/publish pipeline (`.github/workflows/sandbox-guest.yaml`)
builds both arches on a release tag and, only after the guest validation job
and both architecture builds pass, uploads the tarballs + `.sha256` sidecars +
a `sandbox-guest-manifest.json`, mirroring the agent release flow;
`task install-sandbox-guest` / `deploy/agent/install.sh --sandbox-guest` install
onto a host.

### Jailer hardening

Sandboxes run **untrusted** workloads by definition, so their VMM processes
get a hardening barrier VMs (operator-trusted workloads) don't: Firecracker's
own [jailer](https://github.com/firecracker-microvm/firecracker/blob/main/docs/jailer.md)
(#425). `SwiftFirecracker` grew `JailerOptions` and jail-aware spawn/adopt/destroy
in `FirecrackerClient`; the runtime derives deterministic paths per sandbox
from a pure `SandboxJailPlan` (`StratoAgentCore/SandboxJail.swift`). The plan
requires an explicitly allocated uid/gid. Durable assignments are stored in
`VMManifestEntry.jailUID` and reserved before runtime construction after an
agent restart, so create, adoption, and teardown use the same identity as well
as the same layout. Warm templates lease from the same allocator and persist a
small identity sidecar because they are intentionally absent from the workload
manifest.

**The barrier.** Each sandbox's Firecracker is spawned via
`jailer --id <sandboxId> --exec-file firecracker --uid/--gid ... --netns ...`:

- **Chroot**: `<sandbox_jailer_chroot_dir>/firecracker/<sandboxId>/root`
  becomes the process's `/`. Everything the microVM touches is staged inside
  before spawn — the writable rootfs copy and config drive are written
  directly there (jailed sandboxes don't use the flat per-sandbox directory at
  all), the shared kernel/initramfs are hard-linked in (copy across
  filesystems), and the Firecracker API receives in-jail paths (`/rootfs.ext4`,
  `/config.img`, `/kernel`, `/initramfs`). The API socket
  (`/run/firecracker.socket`) and vsock UDS (`/run/vsock.sock`) are created by
  the jailed process under `run/`; the host dials them through the chroot
  prefix. Snapshot files follow the same rule: staged into, and
  loaded from, in-jail paths. Teardown removes the whole jail subtree.
- **Privilege drop**: each sandbox runs as its own uid/gid, leased from the
  host's 65,536-id sandbox range by a forward-walking allocator. The assignment
  is persisted in the workload manifest, and every readable or quarantined
  manifest claim is reserved again before new creates after a restart. A freed
  uid is not the allocator's next candidate, and exhaustion refuses the create
  instead of sharing an identity. Writable artifacts are chowned to the
  assignment. A jailed sandbox whose manifest entry has no `jailUID` can be
  neither adopted nor deleted, because guessing its identity could act on
  another sandbox's jail. A duplicate claim poisons the shared uid against new
  allocation; each already-existing jail can still be adopted and torn down
  using its recorded identity.
- **Network namespace**: every jailed sandbox gets a dedicated netns
  (`strato-sbx-<id>`, created with `ip netns add`) which the jailer enters via
  `--netns` — a compromised VMM sees no host interfaces at all. A network-free
  sandbox's namespace stays empty; a sandbox **with** a NIC gets it wired in
  before the VMM is spawned, by the network orchestrator on the reconcile lane
  (STR-100). The wiring recipe — and why the TAP is created inside the
  namespace rather than moved in (the measured STR-99 failure) — is owned by
  [Sandbox NICs](./networking.md#sandbox-nics); the jail-specific detail is
  that the TAP is created owned by the sandbox's allocated uid, because the
  jailer drops `CAP_NET_ADMIN` before Firecracker's `TUNSETIFF`.
- **Seccomp**: Firecracker installs its own default seccomp filters
  unconditionally; the jailer adds no flag for it and the agent never passes
  `--no-seccomp`. Nothing to configure.

**Resource limits: one owner.** The agent's manifest-based reservation remains
the **only capacity/accounting owner** (what the scheduler sees), and the
Firecracker machine config remains the enforcement point for guest sizing
(vCPUs, guest RAM). The jailer cgroup adds exactly one thing on cgroup-v2
hosts: `memory.max = guest memory + 128 MiB`, a *host-protection backstop*
against a compromised VMM ballooning its host process — it feeds nothing back
into scheduling and is deliberately not a second accounting system. The
jailer never removes the per-VM cgroup directory it creates, so destroy
rmdir's it (after the process exits) and the crash-leftover sweep does the
same. No CPU
cgroup is set (vCPU count already bounds compute; host fairness is the kernel
scheduler's job). Cgroup-v1 hosts get the rest of the barrier and one warning.

**Teardown kills outright.** Destroy sends SIGKILL with no SIGTERM first. A
jailed Firecracker is pid 1 of its own pid namespace and handles no SIGTERM, so
the kernel drops one, and waiting for it to work only delays every delete.

**Policy: `sandbox_jailer_mode`.** `auto` (default) jails when the host can —
agent running as root, the jailer binary present (it ships in the
Firecracker release tarball; `task install-firecracker` and the agent's
default binary probe both know it), and the `ip` tool available — and otherwise
logs a prominent warning and runs unjailed, keeping dev hosts working.
Preflight also checks the complete configured uid/gid range against every uid
in `/etc/passwd`, every gid in `/etc/group`, and every delegation in
`/etc/subuid` and `/etc/subgid`. An overlap is an advisory failure in `auto`,
which retains the other jailer barriers but prominently warns that uid-based
filesystem isolation is not trustworthy, and a gating failure in `required`.
`required` is the production
posture: if the jailer is unusable the agent **does not advertise the sandbox
capability** (the probe reports why) and the runtime refuses creates, because
silently running untrusted workloads unjailed on a host that demanded
hardening is not an option — while *existing* sandboxes stay fully manageable
(adopt/stop/delete need no new jailer spawn), so they never outlive their
deletion unmanaged.
`disabled` is the debugging escape hatch. Related knobs:
`sandbox_jailer_binary_path`, `sandbox_jailer_chroot_dir` (default
`<vm_storage_dir>/jailer` — each jail holds a full writable rootfs copy, so
it belongs on VM storage), `sandbox_jailer_uid_base` (default 1879048192,
`0x70000000`; minimum 65536, with room for the full range). Operators must
reserve the whole range in host account-management policy so a future account
or subordinate-id allocation cannot claim it.

**Adoption across config changes.** Orphan re-adoption always probes both
socket layouts (in-jail first, then flat), so a running sandbox survives an
operator flipping the jailer on or off between agent lives — the process
keeps whatever barrier it was born with until it is deleted (jailed PIDs are
rediscovered by the `--id` argument, since every jail shares the same
in-chroot `--api-sock` path). A persisted `jailUID` remains authoritative even
if the configured allocation range changes, so an existing jail is never
silently re-owned during adoption. VMs (the
`FirecrackerService` path) remain unjailed for now; extending the barrier to
them is future work.

### When the Firecracker process is gone

A sandbox that is neither suspended nor deleted has a Firecracker process, also
while it is stopped. The process can still go away: it crashes, the kernel kills
it for memory, or the host reboots. The sandbox's memory is then lost, but its
disk is not, so it is treated like a machine after a power cut (STR-474):

- It is reported as `stopped`, or as `exited` if its workload had finished. If it
  should be running, the reconciler starts it again on its own, and the workload
  starts from the beginning.
- Starting it builds a new microVM on the disk it has
  (`FirecrackerSandboxRuntime+LostMicroVM.swift`). Files survive, as far as the
  guest had written them out. The sandbox keeps its id, address, jail uid and
  identity nonce, so its checkpoints can still be restored in place.
- After a host reboot, adoption finds the disk and does the same. It creates the
  sandbox again from its image only when there is no usable disk left.
- A checkpoint is used only by a sandbox that is suspended. Once a sandbox has
  been woken, its disk is newer than the checkpoint.

None of this happens before the process is proven gone. An API socket that
doesn't answer is no proof, so the agent searches `/proc` for the sandbox's id,
its jail root and its uid. If it can't tell, the status is `unknown` and a start
fails and is tried again, because two microVMs on one disk would destroy it.

Building a microVM replaces the whole jail. Until the new one is there, hard
links in `<chroot base>/.kept-disks/<sandbox id>` hold on to the disk and the
config drive (`SandboxKeptDisk`), so a failed start or an agent restart in
between loses nothing. The agent links only plain files that belong to the
sandbox's uid, since a jailed process controls what is in its jail.

An agent that stops while it builds a microVM leaves a process that answers but
may have no kernel or drives yet. A kept disk beside a microVM that never
started is the sign of that, and adoption then replaces the microVM. If a disk
can't be inspected, adoption fails and is tried again: only a disk that is
proven missing or unusable lets the sandbox be created from its image.

A sandbox made under the other `sandbox_jailer_mode` can't be rebuilt this way.
One without a process has to be deleted, or is created again after an agent
restart.

## Exec, attach, and workload logs

What makes sandboxes feel like sandboxes: getting into them and seeing their
output (#423). Wire protocol **v8**.

### Guest control protocol v2

The guest agent's vsock surface (port 1024, newline-delimited JSON both ways)
grows beyond `ping`/`get_status`. The accept loop is thread-per-connection
so health polls keep working while streams are active; the first request line
determines a connection's role:

- **Control** (`ping`, `get_status`): request/response, as v1.
- **Exec** (`exec {argv, env?, cwd?, tty?, rows?, cols?}`): the connection
  becomes a dedicated exec session. The guest spawns the process in the
  container context — the workload's resolved env (request env merged over
  it), cwd, and uid/gid — either on a PTY (`tty: true`; output arrives as one
  `stdout` stream, `resize` drives `TIOCSWINSZ`) or on pipes (stdout/stderr
  reported separately). Guest→host: `exec_started`, then `output` lines
  (base64), then a terminal `exec_exit {exit_code}` (killed-by-signal-N
  reported as 128+N, matching the workload convention). Host→guest:
  `stdin`/`stdin_eof`/`resize`. The host closing the connection early kills
  the exec process group. The guest decodes `rows`/`cols` as `u16` and reads
  each request line up to 1 MiB, so the control plane refuses sizes outside
  1–65535 and any request whose encoded `exec` line (as the agent writes it,
  escaping included) would exceed 1 MiB, before a session is created. Resize
  frames outside that range are dropped instead of forwarded (STR-381).
- **Log follow** (`stream_logs {since_seq}`): the workload's stdout/stderr are
  no longer inherited from the serial console — the init captures them via
  pipes, mirrors every chunk to the console (serial debuggability is
  preserved), and appends them to a **256 KiB ring buffer** with a monotonic
  per-chunk sequence number. A follow connection replays retained records from
  `since_seq` (evicted records are silently skipped) and then streams new
  ones. Once every stdio pipe hits EOF and all retained records are delivered,
  the guest sends a terminal `log_eof` so the host can flush a partial final
  line (output that ended without a trailing newline) instead of holding it
  until teardown. Workload stdin is `/dev/null`.

- **File transfer** (`write_files {path, format, mode?}`, `read_files {path}`,
  advertised as `file_transfer` in the `pong` capabilities): the guest answers
  with one `transfer_started` line. After it, both directions carry bytes in
  length-prefixed chunks, and an empty chunk ends a direction. The guest's
  bytes start with one JSON line, `content`, `stored` or `failed`, and the
  contents of a download follow it. The agent passes all of this on unread; the
  control plane parses the line (`SandboxFileTransferReply`). See
  [File transfer](#file-transfer).

**What the host will accept.** Guest→host lines are hostile input by
definition — a trap in the host parser aborts the agent and takes every VM on
the node with it, not just one tenant's session — so `GuestControlProtocol`
(agent-side) is a total function over them: every response either lands inside
these bounds or throws, closing the connection. The walls, all far outside
what the in-repo guest produces (it reads workload and exec output in 8 KiB
chunks), live in `GuestControlProtocol.Limits`:

| Bound | Value | Applies to |
| --- | --- | --- |
| Line length | 1 MiB normally; 4 MiB for the dedicated VM guest-configuration exchange | matches each transport line framer, which fails the channel rather than accumulating an unterminated line; the larger bound covers worst-case JSON escaping of a valid STR-90 intent and observation |
| Decoded stdio payload | 64 KiB | `output`/`log` `data` (checked on the base64 text first, so an oversized chunk is never materialized) |
| Identity fields | 256 B | `sandbox_id`, `nonce` |
| `error` message | 4 KiB | **truncated with a marker**, not rejected — it is purely diagnostic, and throwing would discard the guest's actual complaint |
| `seq` | 2^53 | `log` records; keeps the host's `lastSeq + 1` resume arithmetic clear of overflow |
| `stream` | `stdout` \| `stderr` only | `output`/`log`; the host buffers a partial line per stream *name*, so arbitrary labels would grow host memory without bound |
| `exit_code` | `i32` range | `exec_exit`, `status` |
| `control_protocol_version` | `u32` range | `pong` |

A future guest that wants to stream larger records has to move these
deliberately, on both sides. Note that a *valid* `seq` near its ceiling still
pins that sandbox's follow resume point permanently (the guest only replays
`seq >= since_seq`); it is self-inflicted and silent, and a plausibility check
on per-record seq advance is the outstanding fix.

PID 1 reports the workload's exit through shared status and routes each exec
or file transfer exit to its own waiter. Connection threads start children
outside the registry lock so a slow launch cannot block other sessions.
If a child exits before registration, the kernel retains its status and
reserves its PID. During a launch, the init thread uses Linux `__WNOTHREAD`
for unknown PIDs so it can reap adopted orphans without taking an exit from
the thread that started the child.

### Host bridging and the wire

The agent bridges vsock streams to **guest exec messages** correlated by
`sessionId`. Every `guest_exec_start` carries a required `sessionKind` rather
than inferring lifetime from `tty`: browser/CLI attach sessions are
`interactive`, while `POST /api/vms/:id/actions/run` is `recorded`.
Interactive frames remain ordered WebSocket stream messages and are never
answered with `success`/`error`:
`guest_exec_start/started/input/output/resize/exit/close/closed`. A start is
answered by `started` on success or `closed` (with a reason) on failure.

A recorded VM command has no frontend. The agent closes its stdin locally,
keeps its guest channel alive across a control-plane WebSocket reconnect, and
retains a complete stdout/stderr snapshot under a shared 1 MiB combined cap.
After registration it re-advertises the running session and re-offers a
terminal `exited` or `closed` snapshot until the control plane acknowledges a
durable database disposition. This reconnect guarantee is intentionally scoped
to the same agent process; an agent or host restart still leaves the database
deadline to classify an abandoned command.

Per running sandbox the agent also keeps a long-lived log-follow task
(reconnecting with backoff, resuming from the last seen sequence number),
assembles chunks into lines, and ships each as `sandbox_log {sandboxId,
stream, message}`. The frontend-bound streams react to control-plane
connectivity: when the agent's WebSocket drops, interactive exec sessions are
closed guest-side (a quiet process must not outlive its unreachable frontend)
and log follows are suspended. Recorded VM commands instead keep running as
described above. Log output waits in the guest ring buffer and ships after
re-registration, rather than being consumed toward a socket that cannot
deliver it. The control plane verifies the reporting agent owns the
sandbox (the `vm_log` anti-spoofing rule) and pushes to Loki with labels
`sandbox_id`, `stream`, `source: workload` — the same Loki path VM logs use.
`GET /api/sandboxes/:id/logs` queries them back, mirroring the VM logs
endpoint.

### What commands leave behind

Every command run in a sandbox appends `sandbox.exec.requested`, `.started` and
`.ended` [audit events](../deployment/audit-logging.md#guest-execution-metadata):
who, with which API key, the exact argv, and the exit code (STR-320). They are
audit events and not `resource_events` rows because a command changes no desired
state: such a row would be taken for the mutation that last converged.

What a command reads and prints is copied to Loki by the replica that serves its
client (`SandboxExecRecording`), with the labels `sandbox_id`, `stream` (`stdout`,
`stderr` or `stdin`) and `source: exec`. The session id is packed into the line
instead of being a label, because Loki limits active streams and an agent runs
many commands. In Grafana:
`{sandbox_id="…", source="exec"} | unpack | session_id="…"`.
`GET /api/sandboxes/:id/logs?source=exec&sessionId=…` returns the same, and
needs `sandbox:exec` besides `sandbox:read`. One answer has at most 1,000
entries. To read on, pass the `unixTime` of the last one as `start` (or `end`
when reading backward), and skip the entries of the next answer that you already
have: that one, and any that other commands wrote at almost the same moment.

- Commands with a terminal are not recorded, because a terminal echoes what a
  person types, secrets included. Their audit events are still written.
- A session records at most 1 MiB of output and 64 KiB of input, then says that
  it stopped. Its environment is never recorded, but secrets in arguments, input
  or output are.
- A line is recorded when it is complete, or when the command ends or gets
  input. So a line that stdout began before stderr wrote one can come after it.
- A run records what it returns; output past its `maxOutputBytes` may be missing.
- Like workload logs, recordings are best effort: lines are dropped while Loki is
  down, and retention is Loki's. Without `LOKI_ENDPOINT` only the audit events
  remain.
- VM commands are never copied to Loki.

### Control-plane surface

- `POST /api/sandboxes/:id/exec` — guarded by the `exec` permission (an
  `actionVerbs` entry in `AuthorizationMiddleware`, plus the in-handler check).
  Requires the sandbox running, placed, its agent connected to some replica,
  and the agent at protocol ≥ 8. Returns `201 {sessionId, websocketPath,
  expiresAt, outputMode}`; pending sessions expire unattached after 60s.
  `outputMode` is `raw` by default or `multiplexed` when requested. The latter
  prefixes each binary output frame with `0x01` for stdout or `0x02` for stderr.
- `GET /api/sandboxes/:id/exec/:sessionId/attach` — WebSocket upgrade,
  modeled on the VM console tunnel (in-handler `exec` re-check through the
  evaluator, same-user binding to the pending session). Browser→CP: binary frames are
  stdin, text frames carry JSON `resize` or `stdin_eof`. CP→browser: binary
  frames use the selected output mode; text frames carry JSON
  `ready`/`exit`/`error` controls.
- `POST /api/sandboxes/:id/exec/run` — run one command to its end and answer
  with `{sessionId, stdout, stderr, exitCode, truncated, timedOut}` (STR-315).
  This is the endpoint for scripts and coding agents: no WebSocket, no session
  to attach. It passes the same admission as `exec` and needs the same
  permission. The command has no terminal and an empty stdin. `timeoutSeconds`
  (1–600, default 60) and `maxOutputBytes` (at most 1 MiB, stdout and stderr
  together) are limits, not errors: the caller gets what was printed so far,
  with `timedOut` or `truncated` set. A 502 says whether the command may have
  run. `timedOut` means that the command was stopped at its timeout and has no
  exit code. If it ended by itself while the stop was on its way, the response
  has its exit code and `timedOut` is false. The response waits up to 5 seconds
  for the agent to confirm a stop, and the guest kills the command as soon as its
  connection closes. The replica that holds the agent's socket knows the time
  limit too, and stops the command a second after it if the replicas can't reach
  each other. A guest that doesn't confirm a start within 10 seconds counts as a
  command that didn't start, and the agent stops it. Internally it is an ordinary exec
  session whose client is a `GuestExecCapture` instead of a browser. A client that disconnects doesn't
  stop the command; its timeout does. Proxies in front of the API need a
  request timeout above the longest `timeoutSeconds` in use.
  An agent tool should have its own API key that can only do this; see
  [IAM](./iam.md#the-workload-registry-issue-491).
- `POST /api/vms/:id/exec` and `GET
  /api/vms/:id/exec/:sessionId/attach` — the same mint/attach exchange for a
  running VM, guarded and re-checked with `vm:exec`. The pending session keeps
  a kind discriminator, so a token minted for one resource kind cannot attach
  through the other kind's route even if the UUID and user match. Minting also
  requires a VM created with the Strato guest agent enabled and an assigned
  hypervisor that explicitly advertises `supportsGuestExec`; absence is
  fail-closed. The agent advertises it for QEMU only when the STR-82 AF_VSOCK
  bridge is present and host vsock preflight passes, so the route returns 503
  instead of minting a session the assigned agent cannot execute.

Exec works through **any replica** (STR-316): the POST, the WebSocket, and the
agent's socket may each be on a different one. A minted session is shared for
its 60 seconds, and `AgentSessionRelay` carries the live session to the replica
that holds the agent socket; see
[live sessions across replicas](./multi-replica.md#live-sessions-across-replicas).
The POST answers 503 only when no replica holds that socket. The VM console is
still single-replica: its WebSocket must land on the replica holding the agent
socket. The recorded `actions/run` path has no browser stream: PostgreSQL owns
its operation, and the agent can re-offer its authoritative result to whichever
replica holds the successor socket.

The frontend's sandbox detail page has Terminal and Logs tabs mirroring the
VM page — the terminal drives exec sessions (default `/bin/sh`, PTY, resize
wired to xterm's fit addon), and the logs tab tails the Loki-backed endpoint.
The VM detail page exposes the same `GuestTerminal` and `useGuestExec` through
an Exec tab gated by `vm:exec`, beside the serial Console tab. The terminal
starts a fresh PTY session on each open or explicit retry; switching tabs,
navigating, or losing the connection ends that session and never automatically
restarts the command. Pending POST results are fenced on teardown. VM state
and `guestAgentEnabled` prevent known unavailable starts; the backend's distinct
missing-agent and nonresponding-agent errors provide recovery guidance through
Console. Enabling the channel does not prove that the daemon is installed or
reachable. Interactive exec remains separate from recorded commands authorized
by `vm:runCommand`.

### File transfer

`PUT` and `GET /api/sandboxes/:id/files?path=/absolute/path` move a file or a
whole directory with one HTTP request and without an exec session (STR-314).
They need no program in the image, not even `tar` or a shell.

| | Request | Answer |
| --- | --- | --- |
| Upload a file | `PUT`, any content type, optional `mode=0755` | `{path, type, sizeBytes, sha256, entries}` |
| Upload a directory | `PUT` with `Content-Type: application/x-tar` | the same |
| Download a file | `GET` | the bytes, with `Content-Length` and `X-File-Mode` |
| Download a directory | `GET` | `application/x-tar`, paths relative to the directory |

- **Permission.** Both need `sandbox:exec`, because whoever can run commands
  can already read and write files.
- **Ownership.** PID 1 does each transfer in a child process with the workload's
  uid, gid and groups, so the guest's kernel decides what it may touch.
- **Archives stay in their directory.** An entry with an absolute path, `..`,
  or a way out through a symbolic link is refused.
- **What a directory contains.** Modes, times, symbolic and hard links are kept,
  the latter up to a few ten thousand files, and as separate copies beyond that.
  Other mounted file systems are included, except the kernel's own, such as
  `/proc` and `/sys`. Sockets, pipes and devices are left out in both directions,
  and so is a file that disappears while its directory is being read.
- **Mode of the directory itself.** A new directory gets the mode of the
  archive's `.` entry, which `tar -C directory -c .` writes, and one that was
  there keeps its own. A download has the mode in `X-File-Mode`.
- **Failures are never silent.** A single file is written beside its target and
  renamed once it has arrived whole. An archive that fails partway leaves what it
  had unpacked, and the request fails. A download checks that it can open
  everything before it answers, so a missing or unreadable file has a proper
  status. If it breaks later, the HTTP connection is cut off, which clients
  report as an incomplete transfer.
- **Readiness.** A suspended sandbox is woken. It and a starting sandbox answer
  `503` with `Retry-After`, which `curl --retry` obeys. This differs from exec's
  `202`, which would look like a finished download.
- **Limits.** 2 GiB per transfer (`SANDBOX_FILE_TRANSFER_MAX_BYTES`), 60 seconds
  without progress, 30 minutes in total, and 8 transfers at once per sandbox and
  control-plane replica. Nothing is buffered beyond a stream's window, so a
  slow end slows the other one down. A reverse proxy in front of the control
  plane must not buffer these requests, or the limits start only once it has the
  whole upload. The Compose deployment's nginx is set up for that.

Between the control plane and the agent, the bytes travel in the same stream
messages as connections to sandbox ports, with the targets `write_files` and
`read_files`. An agent advertises them as `sandbox/files-v1`. A sandbox keeps the guest program it was created with, so
one from before this feature answers `501` and must be created again.

The CLI uses the same exchange: `sandbox exec` selects multiplexed non-PTY
output and preserves remote exit status, while `sandbox attach` selects raw PTY
output and starts a fresh shell.

## Connecting to ports (STR-318)

A sandbox has outbound NAT and no address that can be reached from outside.
Its TCP ports are reached through the control plane instead, so access follows
the same permission as exec, `sandbox:exec`: whoever can run commands in a
sandbox can reach its ports already. Any port works, without declaring it
first, and a server may listen on `127.0.0.1` or `::1` only, as development
servers do by default. It works in sandboxes without a network interface too.

```bash
strato sandbox forward <sandbox-id> 3000        # http://localhost:3000
strato sandbox forward <sandbox-id> 8080:80     # another local port
```

Every TCP connection takes the same path, as one *sandbox stream*:

```text
client ─ WebSocket ─ control plane ─ agent's WebSocket ─ agent ─ vsock ─ guest init ─ TCP ─ server
```

- **Client to control plane.** `GET /api/sandboxes/:id/ports/:port/connect`
  upgrades to a WebSocket that is one connection. Bytes are binary frames;
  `SandboxPortFrame` lists the JSON text frames (`connected`, `window`, `end`,
  `error`). A missing permission or a bad port is refused before the upgrade.
- **Control plane to agent.** `SandboxStreamManager` opens a stream to a target
  in the sandbox with the `sandbox_stream_*` messages
  ([wire protocol](./wire-protocol.md#sandbox-streams-str-318)). It needs the
  agent capability `sandbox/streams-v1`, and like exec the replica that holds
  the agent's socket.
- **Agent to guest.** The agent sends `connect_port` on a new vsock connection.
  The guest init connects to the port on its loopback and copies bytes both
  ways. A guest that does not list `connect_port` in its `pong` capabilities,
  such as one frozen in an old checkpoint, is reported as unsupported.

**Flow control.** Each hop allows at most 256 KiB of unread bytes per direction
(`FlowControlledStream`), so a client that stops reading stops the server in
the sandbox instead of filling memory along the way.

**Ends.** Both directions end separately, as TCP's do: a client can finish its
request and still read the answer. Firecracker's vsock has no half-close, so
the guest and the agent mark the end of each direction in the data. A
connection that is cut off is never passed on as one that ended normally.

**Limits.** 128 connections per sandbox, 256 per agent and 1024 per replica.
The gauge `strato_sandbox_streams` counts the open ones, and
`strato_sandbox_stream_refusals_total` those refused for a limit.

**Lifetime.** Open connections count as activity: the sandbox neither expires
by TTL nor is suspended as idle while there are any. Stopping, suspending or
snapshotting it follows the rules for exec sessions. Permission is checked when
a connection opens, not again while it lasts.

## Snapshots, warm start, fork, and mobility

Firecracker snapshots capture the guest **memory + VMM/device state** of a
*paused* microVM — not the disk — and are tied to the Firecracker version,
host CPU, and device topology they were taken with (#426). A Strato sandbox
checkpoint is therefore three artifacts taken as one consistent point in
time, plus recorded compatibility constraints:

- `memory.snap` + `vmstate.snap` — written by `PUT /snapshot/create` as a full
  snapshot. Differential snapshots are not exposed until an end-to-end
  checkpoint policy needs them — see [Open threads](#open-threads).
- `rootfs.ext4` — a copy of the writable rootfs made **while the guest is
  paused**, via `cp --reflink=auto` (a free clone on reflink filesystems —
  btrfs/XFS today, the ZFS pool backend (#350) later — and a full copy
  otherwise). The tiny `config.img` rides along so a jailed restore can
  re-stage its chroot from the archive alone.

### Checkpoint and restore in place

**Checkpoint** (a desired artifact since wire v33): drain host-side vsock connections
(exec sessions end terminally, the log follow suspends keeping its seq
checkpoint — Firecracker refuses to snapshot a vsock device with live
connections) → pause → `PUT /snapshot/create` → copy rootfs + config drive →
resume, or stay paused for **checkpoint-and-stop** (`mode: stop` — exactly
the paused state a control-plane stop produces, so the sandbox converges to
`stopped`). A `checkpointing` guard makes concurrent lifecycle calls
(boot/stop/exec) fail transient and keeps status polls off the drained vsock
channel. A pause that *reports* failure is not a pause that did not happen:
Firecracker waits on its vCPUs for its own 30s budget before answering, so the
request can be abandoned host-side while the guest goes on to stop. The failure
path therefore re-reads the instance state and resumes a guest it finds paused,
rather than assuming one it never stopped (STR-194).

Jailed sandboxes stage the snapshot files inside the chroot (the
jailed VMM writes them) and the runtime moves them out to the host-owned
archive at `<sandbox storage>/<id>/snapshots/<snapshotId>/` — agent-owned
paths beside the sandbox (the volume-snapshot precedent), removed with it.

**Restore in place** (`DesiredSandboxState.restore`, same identity): drain →
destroy the current Firecracker process → re-stage the layout from the
archive (for a jailed sandbox the whole chroot is rebuilt; kernel/initramfs
are deliberately absent — a snapshot load never reads the boot source) →
spawn a fresh process → `PUT /snapshot/load` (`resume_vm: true`) → guest-agent
health check (ping + identity nonce, which the checkpointed memory carries) →
best-effort `sync_clock` over vsock (the restored guest's wall clock froze at
checkpoint time; PID 1 sets `CLOCK_REALTIME`) → log follow resumes from its
seq checkpoint. The restored device topology re-binds the original vsock UDS
path, and a NIC comes back the same way: its TAP name derives from the sandbox
id, which a restore in place does not change, so the checkpoint already names a
device that still exists. What the restore *does* have to guarantee is that it
still exists **before** the load — a snapshot is loaded resumed, and a resumed
guest transmits immediately — so the reconciler re-realizes the whole host-side
attachment (netns, veth, TAP, `tc` filters, OVS port) first. That is idempotent,
and it is what covers a namespace a crash sweep removed and an attachment this
agent life never learned because the sandbox was adopted rather than created
here.

This happens while the old microVM is still there, because the old guest is only
destroyed once the archive has been checked. Its VMM holds the TAP open, so the
kernel refuses to delete or recreate the device (`Device or resource busy`). The
plan tolerates that and keeps the TAP: a jailed VMM can only have opened a TAP
owned by its own uid, so the owner is already right. If the network can't be
realized, the restore fails without the usual rollback, which would delete the
running guest's port, veth and namespace.

### Snapshot rows and convergence

`SandboxSnapshot` rows track status (`creating`/`ready`/`deleting`/`error`),
size, agent placement, and the compat constraints (Firecracker version,
architecture, guest control-protocol version, fork layout, CPU template), and
when the last identity credential the guest was handed expires.

A snapshot is a **desired artifact** since ADR 0001 stage 8 (STR-150, wire
v33): capture, delete and export are desired state the owning agent converges
on, and the row is a `ConvergingResource` with its own generation and
finalizer. `POST /api/sandboxes/:id/snapshots` and `DELETE` answer `202
{resource, targetGeneration, mutationId}`; the client polls the snapshot's
`conditions`, where `converged` and a `degraded` naming the target generation
are mutually exclusive. The delete's row survives until the agent's full-list
report omits the artifact. See
[the storage doc](./storage.md#snapshots-and-checkpoints-as-desired-artifacts)
for the shared shape, including retention.

Two sandbox-specific details. **Checkpoint-and-stop writes two halves in one
transaction**: `captureMode: .stop` on the artifact — read by the agent only
while the artifact is absent, so a replayed sync cannot re-pause a live guest —
and `desiredStatus: .stopped` on the sandbox itself, without which "and stop"
would last exactly until the next level-triggered pass. And the source host's
**CPU model** is recorded at admission rather than waited for: it is a fact
about the *agent*, which the agent's own report has no reason to carry, and an
un-templated snapshot needs it to be mobile at all.

`restore` is an **edge-nonce** on the sandbox's desired entry (wire v34, ADR
stage 9, STR-151). Loading a checkpoint back over a live microVM is genuinely an
edge rather than a state, so it became one by being counted:
`DesiredSandboxState.restore` carries a monotonic generation and the snapshot to
load, and the agent applies it once against the record it keeps in its own
durable manifest — a dropped or replayed sync converges rather than rewinding
the guest twice. The edge-nonce field is part of the protocol major 1 baseline,
so every agent that can register understands it. Restore pins to the snapshot's agent —
until the snapshot is exported (see
[Snapshot mobility](#snapshot-mobility)) — and flips desired state to
`running` in the same transaction (IPAM allocations stay held while
checkpointed, so the sandbox keeps its addresses). Snapshot storage draws
from the shared storage quota pool (#415): admission reserves the
guest-memory size as an estimate, the agent's reported actual sizes replace
it, and quota resync sums non-error snapshot rows.

### Warm start

Warm start (#426, folded in from #425) turns sandbox creation from "boot a
guest" into "restore a snapshot": the agent boots one throwaway **template**
microVM per (image, guest version, Firecracker build, machine shape) to the
ready-to-launch point, snapshots it, and provisions subsequent sandboxes for
that combination by restoring the template instead of cold-booting. Purely
agent-internal — no control-plane API — and every
warm failure falls back to a cold boot, so the feature trades only latency,
never correctness. `sandbox_warm_start` (default true) gates it;
`sandbox_warm_cache_max_size_gb` (default 20) bounds the template cache at
`<vm_storage_dir>/warm-snapshots/`, LRU-swept like the image caches.

**Keyed on the NIC shape, too.** A snapshot load can repoint a device but never
add or drop one, so a template built without a network device could only ever
produce a sandbox without an interface — reporting perfectly healthy while being
unreachable. `WarmSnapshotKey` therefore carries the NIC count (STR-104), which
makes that combination a cache *miss* and a cold boot rather than a silent
mis-provision. A template for networked sandboxes is built with a throwaway TAP
in its own namespace, attached to nothing: a template has no logical port and
needs no connectivity, because the held guest never addresses the device. All
that has to survive into the snapshot is the device itself. (A pre-1.12
Firecracker cannot remap it on load at all, so there a networked sandbox is
simply cold-only — the honest trade, and it costs latency rather than
correctness.)

**Jailed-only.** Snapshot vmstate records drive/vsock backing files *by
path*. Jailed, those paths are chroot-relative constants (`/rootfs.ext4`,
`/snapshots/...`) identical in every jail, so a template snapshot loads
cleanly under any new sandbox's chroot with different files staged at the
same names. Unjailed, the recorded paths are the template's absolute host
paths — gone after template teardown — so warm start silently deactivates
on unjailed runtimes rather than restoring against deleted files. Template
builds run in the background (one at a time — a template is an unaccounted,
guest-memory-sized microVM), coalesced per key, with failures retried no
sooner than 15 minutes; crash-leaked templates are swept on the first
create of the next agent life (their self-describing `warm-template-` id
prefix is what makes that safe without manifest bookkeeping).

**The held point.** A template's config drive sets `warm_hold: true`: the
guest boots fully — mounts the rootfs, switch_roots onto it, starts the
vsock listener — but parks in the `held` state instead of resolving and
spawning a workload. That point is deliberately **before any per-sandbox
identity is consumed**: no workload argv/env, no network identity (a template
is shared across sandboxes, so it carries no NIC at all — see
[Guest networking](#guest-networking)), nothing but the
template's own throwaway nonce in memory. This is the "snapshot before
identity" sidestep the issue calls out: it keeps most of the fork-identity
problem (#427) off the table.

**Template build**: cold-provision under a throwaway id with `warm_hold`
set → boot → verify over vsock that the guest actually reports `held` with
the template's identity (an older guest ignores the unknown field and execs
the image's default command — that build is abandoned rather than
snapshotted) → pause → snapshot → copy the template's rootfs **as of the
snapshot** (the held guest has it mounted, so restores must clone exactly
these bytes, not the pristine image) → publish into the cache with an
atomic rename, alongside a meta sidecar recording the template's id +
nonce → tear the template down.

**Warm provision + launch.** Create stages the new sandbox's jail with
reflink clones of the template's rootfs/vmstate, its memory (see
[Shared snapshot memory](#shared-snapshot-memory)) and the sandbox's
*own* config drive, then `PUT /snapshot/load` without resuming — landing in
`Paused`, exactly where a created-but-not-booted sandbox sits. For a networked
sandbox the load carries `network_overrides`, pointing the template's device at
this sandbox's TAP (STR-104). Boot resumes
it and requires the guest to answer in the `held` state with **exactly the
template identity recorded in the cache meta** (so a workload can never be
launched into some other process answering on the deterministic UDS); it
then sends `sync_clock` and the `launch` control request — carrying the
sandbox id, nonce, image config + overrides (the guest resolves them with
the identical cold-boot merge rules), 32 bytes of host entropy the
guest mixes into `/dev/urandom` as best-effort warm-template divergence, and
the NIC's L3 configuration for the device the load just remapped — and
verifies the guest now echoes the new identity. Unlike the entropy and the
hostname, the network block is **not** best effort: a guest that dropped it
(one predating control protocol v4) would spawn the workload on an unaddressed
interface and answer healthy, so a networked launch is refused against such a
guest and the sandbox demotes to a cold boot. The
launch payload is reconstructed from the staged config drive, so the flow
survives agent restarts between create and boot with no extra persisted
state (identity delivery rides vsock rather than a guest re-read of the
config device, whose pre-snapshot page cache could serve the template's
stale bytes). The guest adopts the delivered identity only after the
workload actually spawns, so an interrupted launch (an agent crash
mid-flow) leaves it held under the template identity and the next boot
simply retries; boot also re-launches a held guest that already echoes the
sandbox identity, covering skewed guests that swapped early. A failed
launch demotes the sandbox to a freshly cold-provisioned microVM —
re-materialized with the create-time registry credential, provisioned
before the held guest is destroyed — and boots it once with warm launch
disallowed, so convergence can neither wedge nor loop.

One more mechanical enabler: every config drive is padded to one fixed
capacity (`SandboxConfigDrive.standardBlockImageBytes`, 256 KiB — part of
the warm key) so the config device's size always matches what the template
snapshot recorded, whatever document it carries; documents that exceed it
are cold-only. Boot logs `bootPath=warm|cold` with `bootMillis`, which is
the measurement hook for the cold-vs-warm latency comparison on strato-dev.

### Shared snapshot memory

Sandboxes that start from the same warm template, or are forked from the same
checkpoint, load the same memory file, so the host keeps one copy of every page
they have not changed (STR-273,
[ADR 0019](../adr/0019-share-snapshot-memory-through-one-file.md)). Firecracker
maps the file privately: pages load when the guest first touches them, and a
write gives that guest its own page.

`SandboxMemoryBaseStore` keeps the files in
`<jailer chroot base>/.shared-memory/`, one per project and snapshot, owned by
root and read-only. Each jail gets a hard link. The rules:

- **Only within a project.** `SandboxSpec.memory_sharing_scope` carries the
  project id. Without it, or on an unjailed runtime, nothing is shared.
- **Never write to or `chown` the memory path in a jail.** It can be a link that
  other sandboxes have mapped. To replace the file, unlink it first, which is
  what `reflinkCopy` does.
- **Unused files go by themselves.** A file no jail links is removed when a
  sandbox is deleted, when the agent starts, and when its checkpoint is deleted.
- **Sharing is an optimization.** If it fails, the sandbox gets a private copy
  and the agent logs a warning. `sharesMemory` in the restore log says which one
  it got.

A sandbox that is suspended and started again loads its own checkpoint, so it no
longer shares.

### Create and start in one request

`POST /api/sandboxes` with `start: true` writes the new sandbox as desired
running, so its agent creates and boots it in one pass. A separate `start` has
to wait until the create converged, and then for another desired-state sync with
its own network pass. It needs `sandbox:start` on the project besides
`sandbox:create`. Without `start` the sandbox is created stopped. The CLI's flag
is `strato sandbox create --start`.

### Fork into a new sandbox

`POST /api/sandboxes` accepts `restoreFrom: <snapshot UUID>` instead of an
image (#427). The caller needs `read` on the source `sandbox_snapshot` and
`create_resources` on the target project. Machine and process overrides are
rejected: the fork preserves the checkpointed image, vCPU/memory shape,
entrypoint, command, working directory, and — since STR-104 — NIC shape, while
the target supplies its own name, project, environment, TTL, and
[environment variables](#environment-variables-of-a-fork).
`sandboxes.restored_from_snapshot_id` records lineage;
the API and web detail page expose it, and the snapshot list offers the fork
action.

Snapshot artifacts start agent-local, so scheduling pins to the snapshot's
`agent_id` (wire protocol **version 12**) until the snapshot is exported —
then any compatible agent is a candidate (see
[Snapshot mobility](#snapshot-mobility)). The agent
also captures the checkpointed guest's own control-protocol version from its
versioned `pong` and persists it on the snapshot. Fork admission and placement
require guest control protocol v4 or later. An upgraded agent therefore cannot mistake
an older guest frozen in memory for one that satisfies the current identity,
networking, and re-identification contract; legacy or unknown snapshots remain
visible only for inventory and deletion. Snapshot creation also persists a
fork-layout version only for jailed
sources; unjailed and legacy snapshots remain in-place-only because their
Firecracker device paths cannot be reused under a new jail root. The runtime
repeats the guest capability check after loading the checkpoint as defense in
depth. The agent
reflink-copies, or normally copies, `rootfs.ext4`, `vmstate.snap`, and
`config.img` into a new jailed sandbox layout, stages the memory file (see
[Shared snapshot memory](#shared-snapshot-memory)), and loads the snapshot
resumed. It first proves that the resumed guest has the source
sandbox id + nonce, then sends a one-shot `reidentify` request over the
restored vsock listener. That request supplies a fresh target nonce,
hostname, host entropy, wall clock, and — for a networked fork — the target's
own NIC configuration (STR-104); PID 1 strictly reseeds `/dev/urandom`,
rewrites machine-id when the image provides one (scratch/distroless images may
omit `/etc` entirely), sets the hostname and `CLOCK_REALTIME`, re-addresses the
NIC, and swaps its reported sandbox identity last. Retained guest log history
is cleared at that boundary (sequence numbers and live stdio writers continue),
so source output is never replayed under the target. A second ping must return
the target id + nonce before the agent publishes the sandbox as managed. The
target config drive is then rewritten with the new identity — and the new
network block — so adoption and future snapshots remain self-describing.

The create transaction always allocates a new sandbox row, MAC, and IPAM
reservation, and since STR-104 that includes the NIC: the load repoints the
checkpointed device at the target's TAP and `reidentify` gives the guest the
target's addressing.

A load can repoint a device but never add or drop one, so the fork's **NIC
shape must match the checkpoint's** — which makes the NIC part of what a fork
*inherits*, like its image and machine shape. Naming no network gets the
source's (its own MAC and IPAM allocation, though: sharing those with a
possibly-live source is what re-identification exists to prevent); naming one
explicitly still works, and is the only option for a fork landing in a
different project, since networks are project-scoped. The security groups on the
source's NIC come along too, as they are at the time of the fork. Only a request
that names groups, or a fork in a different project, gets others; there the
default is that project's default group, which lets all traffic out. What is refused with
`409` is a fork asking for a network the checkpoint has no device for. So is a
networked fork of a snapshot whose guest is below control protocol **v4** — a
v3 guest decodes `reidentify` but drops its `network` field, and would come up
holding an address that generally still belongs to a live sandbox. The agent
re-checks the shape against the archived config drive, which is the exact
witness (the runtime writes a `network` block precisely when it configures a
Firecracker NIC), and refuses permanently.

### Fork many at once

`POST /api/sandboxes/:id/snapshots/:snapshotId/fork` makes up to 32 forks of one
snapshot in a single call (STR-321), for example to try several approaches to
one task from the same prepared checkout:

```json
{
  "forks": [
    { "name": "attempt-a", "env": { "TASK": "rewrite the parser" } },
    { "name": "attempt-b", "env": { "TASK": "patch the parser" } }
  ],
  "env": { "MODEL": "large" },
  "ttlSeconds": 3600
}
```

- Send `forks` for forks that differ, or `count` for identical ones, never both.
- `env`, `ttlSeconds`, `resourceClass`, and the network settings apply to every
  fork. An entry's own `env` wins over the shared one.
- Forks don't inherit the source's resource class. They are guaranteed unless
  the request names another `resourceClass`.
- Forks without a name are numbered from `name`, or from `<source>-fork`. A
  base that is too long for the ending is shortened.
- Project and environment default to the source's.

The `202` answer lists the created sandboxes in request order, each with the
generation it is converging on. Names, addresses, quota, and rows are taken in
one transaction, so the call creates **all of the forks or none**. Placement
happens afterwards and separately for each fork, as for any other sandbox, so
one may still fail to start. The caller needs `sandbox:read` on the source and
its snapshot, and `sandbox:create` on the target project. An `Idempotency-Key`
covers the whole batch.

### Environment variables of a fork

`env` is laid over the source's variables: a name that isn't sent keeps its
value, and a variable can't be removed. It works the same for a single
`restoreFrom` fork.

A process keeps the environment it started with, and the processes in a
checkpoint are already running. So **the workload that was running when the
snapshot was taken does not see a fork's variables**. The control plane adds
them to every command run in the fork instead, and variables sent with the
command win over them. Start the work that differs with
`POST /api/sandboxes/:id/exec`.

### A safe point to fork a coding agent

1. Create a sandbox whose main process only waits, such as `sleep infinity`.
2. Run commands that clone the repository, install dependencies, and warm the
   build. Let each one finish.
3. Take the snapshot now: **before** starting an agent, a language server, a
   dev server, or anything else that signs in or holds a connection open.
4. Fork it once per attempt, with the task in `env`.
5. Start the agent in each fork with a command. It opens its own connections
   and reads its own variables.

Connections that are open in a checkpoint do not survive a fork. Tokens and
session IDs that are in memory or on disk are copied into **every** fork, so
pass credentials in step 4 or 5 and not in step 2.

### Clone-safety policy

Cold-created sandboxes attach Firecracker's entropy device where the running
VMM supports it, and snapshot resume receives a new VM generation id from
Firecracker. Fork additionally requires the explicit guest RNG reseed above.
These measures diverge future randomness, identity, and time, but cannot make
all duplicated application memory safe: a checkpoint can contain reusable
tokens, application-generated identifiers, and TCP state. The API/UI therefore
states that inherited TCP connections are not portable. Operators must
checkpoint at an application-safe boundary and reconnect external services in
the fork.

To avoid multiplying or rewinding the exact same live state unexpectedly, a
snapshot with live descendants cannot be deleted or restored in place, and
its source sandbox cannot be deleted. Desired-state reconciliation may need
the original agent-local archive to recreate a fork after host/process loss,
so the snapshot remains a conservative lifetime dependency: delete the forks
first. Fork admission and all three destructive transitions—including
TTL/retention expiry of the source—take the same transaction-scoped Postgres
advisory lock per snapshot, then re-read status, source deletion/restore state,
and descendants in the transaction that writes their new state. Thus a racing
fork either commits lineage before deletion checks descendants or observes the
snapshot/source transition and is refused.
The target retains the opaque lineage UUID for audit/display.

**Identity (STR-173).** A fork is a new IAM principal: the create transaction
registers it under its own `spiffe://<td>/sandbox/<fork-id>` (STR-166) and it
inherits none of the grants its source's principal holds. The archive carries no
identity material, and `SandboxForkIdentitySafetyTests` pins that for the config
drive, `launch`, `reidentify` and the archive's file set. Guest memory is the
one place a delivered credential could survive into a fork, so every checkpoint
records when the last credential its guest was handed expires, and a fork before
that instant is refused with `409` and `Retry-After` (STR-382). No guest is
handed one yet, so today the record always says "none" — see
[guest-identity](./guest-identity.md#rotation-revocation-migration-and-forks).

### Snapshot mobility

Export makes a checkpoint durable and portable (#428):
`POST /api/sandboxes/:id/snapshots/:snapshotId/export` (202, wire protocol
**version 14** for the transfer client and **v33** for the entry) records that
the snapshot's artifacts should *also* exist in project storage. A **placement
fact**, not a verb, since STR-150: the desired entry carries one upload slot
per artifact, the agent converges by streaming to them, and the snapshot's
`conditions` stay unconverged until the copy is complete. Withdrawing an export
plans nothing on the agent — un-exporting is the control plane's own
object-store bookkeeping.

Bytes flow through the control plane into the image object store
(`ImageObjectStore`, filesystem or S3) under
`sandbox-snapshots/{projectId}/{snapshotId}/...` — agents never talk to the
store directly, mirroring image downloads. The transfer routes authenticate
the agent's SPIFFE SVID forwarded by the Envoy mTLS sidecar
(`AgentMTLSAuthenticator`, the v13 image-download model; both Envoy configs
add an agents-only RBAC route for them). Uploads accept nothing else. The
upload route hashes and sizes each stream as it lands
(integrity material is never agent-supplied), records per-artifact entries on
the snapshot row, and stamps `exported_at` on the PUT that completes the set.
The agent saying "I finished uploading" is deliberately never what stamps it:
only a copy this route hashed itself may authorize a cross-agent restore. An
existing `exported_at` is left alone by a re-upload, so a re-export that dies
partway cannot demote a snapshot whose stored copy is still complete and valid.
Deleting the snapshot (or cascading its sandbox) deletes the exported prefix.

**Downloads by people (STR-400).** The download route also serves a signed-in
user or an API key that holds `sandbox:export` on the snapshot. `sandbox:read`
is not enough: the files contain everything the guest had in memory. Three rules
apply only here:

- The snapshot must be exported in full, otherwise the answer is `409`.
- A snapshot whose memory may hold a live identity credential is refused with
  `409` and `Retry-After`, exactly like a fork (STR-382).
- Each download, and each refused or failed one, leaves an `api.request` audit
  event with its status, even with `AUDIT_INCLUDE_READS` off. The web UI
  asks for one byte before it starts a download, so that it can show a refusal.
  Its downloads therefore leave two events, a `206` and a `200`.

A request that carries a client certificate is only ever treated as an agent's.
The web UI lists the four files under **Download** on an exported snapshot.

An exported snapshot unlocks:

- **Cross-agent restore** — `.../restore` no longer requires the sandbox to
  sit on the snapshot's agent. The target must satisfy the recorded compat
  constraints (`SandboxSnapshotCompatibility`): wire v14, same architecture,
  the **same Firecracker version** (probed from `firecracker --version` at
  registration and carried on `HypervisorSupport.version`), and a matching
  guest CPU surface — either the snapshot records a CPU template, or the
  source and target hosts report identical CPU models. Missing information
  is always incompatible.
- **Cross-agent fork** — fork placement widens from the pinned agent to
  every compatible agent, and survives losing the snapshot's home agent
  entirely. Sync assembly injects checksummed download descriptors into
  `restoreFrom` (relative paths the agent fetches over SVID mTLS); the restore
  nonce carries the same descriptors, minted at assembly rather than stored so a
  nonce that waits in the desired state never goes stale. The target agent stages the
  archive into an LRU-swept import cache
  (`<sandbox storage>/snapshot-imports/`, sharing the warm-cache byte
  budget), verifying each artifact's size and SHA-256 before the atomic
  publish; concurrent forks of one snapshot on a host share a single
  download. The disk's holes stay holes, so the cache makes room for its data
  once that has arrived, not for its size.

**CPU templates** are the mobility keystone: `POST /api/sandboxes` accepts
`cpuTemplate` (validated against Firecracker's static templates — C3/T2/
T2S/T2CL/T2A on x86_64, V1N1 on aarch64), applied at boot and thereby baked
into every checkpoint. The decision is deliberately create-time-only — a
template can never be applied at restore time, and an un-templated snapshot
only restores on identical CPU models. Templated creates are gated on v14
agents (an older agent would silently boot passthrough); the template is
part of the warm-snapshot cache key.

## Guest networking

A sandbox models **at most one NIC** on a `LogicalNetwork`, reusing the VM
`NetworkSpec` (#416) so agents realize it through the same OVN paths as VM
NICs. The interface row, MAC, and IPAM allocation are created at sandbox
create, so the address is reserved and stable from day one. Agent-side,
STR-100 wires a veth + TAP into the jail's network namespace and binds it to
OVN before the VMM is spawned. The mechanics — the tc-redirect-tap topology,
why the TAP is created inside the namespace rather than moved in (the measured
STR-99 failure), teardown, MTU, and host requirements — are owned by
[Sandbox NICs](./networking.md#sandbox-nics) in the networking doc; this
section owns the sandbox-side status.

**The guest configures its own NIC** (STR-101). The config drive grew a
`network` block at schema v2 — MAC, per-family address/prefix/gateway, MTU,
resolvers, search domain, hostname — and the init applies it: `lo` up (for
every sandbox, networked or not), the NIC matched **by MAC**, addressed,
routed, and `/etc/resolv.conf` + `/etc/hosts` written into the rootfs before
the switch. Four decisions worth keeping:

- **Static, not DHCP.** The control plane's IPAM knows the address before the
  microVM boots, so a DHCP exchange would spend a cold-start round trip — and
  a client binary in a size-optimized initramfs — rediscovering it. OVN's
  responder stays programmed for the port, so an image that runs its own
  client keeps working; the guest just must not depend on one.
- **Fatal on failure.** A half-configured interface is indistinguishable from
  a healthy one host-side, so the init powers the microVM off rather than let
  a sandbox report `running` with a dead NIC. The resolver files are the
  exception (best effort — a read-only rootfs is legitimate), and `/etc` is
  created rather than assumed for scratch/distroless images.
- **The network's own resolver, on link.** The block carries the addresses of
  the network's CoreDNS server (see [dns.md](./dns.md)) as `link_resolvers`.
  They are link-local, so the init adds a host route to each one: through the
  default gateway they can't be reached. They replace `nameservers`, the
  network's `dnsServers`, which that resolver forwards to itself. It is a
  separate field so that an init that predates it, in an older guest image or
  checkpoint, keeps using `nameservers` and not an address it has no route to.
  Two things follow, as for a VM with a static address. The `dnsServers` are
  asked from the host, so a server that only guests can reach works only with
  the network's resolver turned off. And turning the resolver on or off reaches
  a sandbox only when it is created again.
- **Schema v2 is the only supported drive.** Network-free and networked
  sandboxes both carry schema v2 plus a non-empty sandbox identity and nonce.
  The guest and host reject any other schema, so a separately distributed old
  image or checkpoint is upgraded by recreation, never by a fallback read.

**Not on the config drive: metadata routes.** A VM's static guest gets
explicit routes to the instance-metadata addresses from its cloud-init seed,
and a DHCP guest gets the v4 half via option 121 (STR-53). A sandbox guest is
static *and* runs no DHCP client, so it gets neither — `metadataEnabled` is
carried on the NIC's spec but ignored when the guest's network block is built.
Instance metadata for sandboxes is unimplemented rather than deliberately
excluded; delivering it means on-link routes like the ones for
`link_resolvers`, and it belongs with whichever arm picks up sandbox metadata
rather than with the interface bring-up.

### The NIC reaches the wire per agent, never fleet-wide (STR-103)

What used to withhold every sandbox `NetworkSpec` was a global
`SandboxSpecBuilder.guestNetworkingSupported = false` (#524). Flipping a
fleet-wide constant was never an option: three of the things a sandbox NIC
needs are installed independently of the agent binary, so no wire version and
no other capability implies them.

- **OVN.** The veth + in-namespace TAP recipe is OVS all the way down, and
  Firecracker's only network backend is a TAP opened by name. An agent in
  `network_mode = "user"` resolves the NIC to `.userMode` and can realize
  nothing.
- **The jailer.** The NIC lives in the jail's network namespace. An unjailed
  sandbox has no namespace to attach into and no privilege boundary the
  attachment protects, so `sandboxNICPlacement` refuses rather than quietly
  realizing it in the host namespace.
- **The guest image.** Installed separately at `sandbox_guest_image_path`, so
  the agent's version is not evidence of its guest's. A guest that predates
  STR-101's `network` block refuses a config drive stamped v2 — correct, but
  it would fail every sandbox create on that host, permanently.

So the agent probes all three at every registration
(`SandboxRuntimeProbe.probe` → `AgentRegisterMessage.sandboxNetworkingCapable`,
persisted on the agent row), advertises `sandbox_networking` in its display
capabilities, and logs a warning naming the specific blocker when it runs
sandboxes but cannot network them. The guest half is read from `guest.json`,
whose manifest schema is **v2** with a required top-level `capabilities` list;
the agent accepts exactly v2, so an older installed image disables sandbox
placement until it is replaced. A named
capability rather than a config-drive version number: an initramfs built
without the bring-up path would still *parse* a v2 document.

The control plane reads the flag twice, and the two answers are deliberately
different:

- **Placement refuses.** A sandbox that has a NIC only places on a host with
  the capability (`SchedulerError.sandboxNetworkingUnsatisfied`), on a host
  with overlay networking, and — if its network is site-pinned — in that site.
  Booting it without the NIC was the alternative and is worse: the API keeps
  reporting the address IPAM allocated while the workload is unreachable, and
  nothing later notices.
- **Assembly withholds.** `DesiredStateAssembler` omits `SandboxSpec.network`
  for a host that does not advertise the capability, and logs which sandbox and
  host. Placement means a *new* networked sandbox never lands on such a host, so
  this covers two cases: a control plane upgraded ahead of its agents — every
  sandbox NIC ever allocated has been waiting control-plane-side, and sending
  them all at once is exactly the mass failure above — and a host that lost the
  capability under a sandbox already on it (guest-image rollback, OVN down,
  jailer deconfigured).

**Security groups** (STR-102) arrive in two halves, at different times. The
groups themselves are seeded into `DesiredStateMessage.securityGroups` for
every topology authority regardless, so their port groups and ACLs exist before
any sandbox port does — a memberless port group filters nothing, and having it
already there means the first sandbox port on a newly-capable host joins it
immediately instead of parking on `DependencyPendingError`. The per-NIC ids
ride inside the `NetworkSpec`, so they arrive with it: the port joins the drop
group before the veth goes live, the same ordering guarantee a VM's TAP gets,
because the agent's port-create path is shared.

`SandboxDetail.securityGroupsEnforced` reports `null` with no NIC to judge,
`false` on a host that cannot realize one (no port exists to filter) or an
unauthored site, `true` otherwise. Attaching a group to a sandbox on a
non-capable host is refused with a `409` for the same reason. Details in
[Security groups](./networking.md#security-groups).

**`true` is a statement about the host, not about the microVM**, and that
approximation is exact for a VM but not for a sandbox. A VM's OVN port already
exists, so the topology authority updates its port-group membership out of
band. A sandbox's port is created *with the sandbox*: `bootSandbox` starts or
resumes the existing microVM rather than re-provisioning it, and
`sandboxStatusSteps` plans nothing for `.running`/`.running` — so neither a boot
nor `POST .../restart` (a desired-running generation bump) attaches a NIC that
was absent at create. Only delete-and-recreate does. A sandbox created on a host
before that host advertised sandbox networking therefore reads `true` once the
host is upgraded while having no interface. The population is every networked
sandbox predating STR-103, and it ages out with sandbox TTL and the retention
sweep.

An exact per-sandbox verdict needs an observed NIC signal, and the ordering
matters: `ObservedSandboxState` carries no such field, and the obvious source —
`FirecrackerSandboxRuntime.Managed.networkAttachments` — is in-memory and is
*not* recovered by `adoptSandbox`, so reporting it today would read `false` for
every correctly-networked sandbox after an agent restart. Recovering the
attachment at adoption comes first; the wire field and the verdict fold are
cheap after that.

One arm is still queued: **recovering a sandbox's NIC at adoption**, and the
observed signal it unlocks — see the enforcement caveat above. (The restore
path now hands the runtime a freshly realized attachment, so a restored sandbox
is the one case where an adopted entry does regain its NIC; every other adopted
sandbox stays blank until this lands.)

### Networked snapshots (STR-104)

A Firecracker snapshot captures a device *set*, and a load can repoint a device
but never add or drop one. Once a sandbox has a NIC that touches all three
snapshot paths, each differently, and all three are now covered:

- **Restore in place** needs no remap at all: the sandbox keeps its identity,
  and its netns and all three device names derive from that id, so the
  checkpoint already names devices that still exist. What it does need is for
  them to exist *before* the load — see
  [Checkpoint and restore in place](#checkpoint-and-restore-in-place).
- **Warm start** keys the template cache on the NIC shape, so a no-NIC template
  is a miss for a networked sandbox rather than a silent mis-provision, and
  builds NIC-shaped templates against a throwaway TAP — see
  [Warm start](#warm-start).
- **Fork** repoints the checkpointed device at the target's TAP and re-addresses
  the guest inside `reidentify`; the NIC joins what a fork inherits, and a
  guest-v4 gate covers the re-addressing — see
  [Fork into a new sandbox](#fork-into-a-new-sandbox).

Two host requirements run through all of it. Repointing a device is Firecracker
`network_overrides` on `PUT /snapshot/load`, which arrived in **1.12.0**; an
older VMM rejects the whole request body rather than ignoring the field, so the
version is a hard gate — checked at fork placement and admission from the
agent's registered `HypervisorSupport.version`, and again agent-side from
`firecracker --version`, which is memoized only when it actually answered (a
probe that timed out is a retry, not a permanent "no"). And re-addressing the
guest is control protocol **v4**, which the agent learns from the guest's own
versioned `pong` — never from its own build, since the guest image is installed
separately. Neither gate degrades a
network-free sandbox: those keep checkpointing, warm-starting and forking on any
Firecracker and any guest that was already good enough.

**What the fork's L3 boundary actually covers.** The guest flushes every
non-link-local IPv6 address on the device but only the *primary* IPv4 one —
`SIOCSIFADDR` sees no further — so a forked workload that had added its own
IPv4 address with netlink keeps it. And the checkpoint is loaded resumed, so
between the load and the `reidentify` the guest is briefly live under the
source's MAC and IP. Neither reaches the network: OVN `port_security` on the
fork's port was programmed from the fork's own allocation before its veth went
live, so anything else is dropped at the switch. The gap is the guest's view of
itself, not the L2 domain's — see
[Sandbox NICs](./networking.md#sandbox-nics).

## Quotas, TTL, and expiry

**Quota accounting** (#415): sandbox vCPUs and memory draw from the *same*
`ResourceQuota` pools as VMs — `calculateActualUsage` and the reservation
resync sum both workload kinds — while the count limit is a separate
`max_sandboxes`/`sandbox_count` pair (backfilled from `max_vms`), so
sandboxes never silently consume VM slots. Reservation happens in the create
transaction (`QuotaEnforcementService.reserveSandbox`) and releases when the
row is removed (deletion confirmed by agent report, or direct deletion for
unplaced/agent-offline sandboxes). Sandboxes reserve no storage — though
snapshots do, from the shared storage pool (see
[Snapshot rows and operations](#snapshot-rows-and-operations)).

**TTL and auto-expiry** (#424): sandboxes are ephemeral, and
`sweepExpiredSandboxes` (on the `AgentService` heartbeat tick, a
cluster-singleton under the `sandbox_expiry` sweep lock) is what makes that
real. It deletes on two clocks: **idle TTL** — `ttl_seconds` past durable `last_active_at` (initially creation),
surfaced to clients as the derived `expiresAt` and counted down on the
detail page — and **retention** — an exited or errored sandbox keeps its
terminal record (status and exit code) for `SANDBOX_RETENTION_HOURS`
(default 24; a non-positive value keeps terminal records forever), then the
row goes. Errored sandboxes are included because they are terminal too and
would otherwise hold their quota indefinitely. Both take the *same* path as
`DELETE /api/sandboxes/:id` — a `resource_events` row attributed to the
**system** actor, so the unattended deletion stays auditable, plus desired
`.absent` in one transaction, then agent teardown or, with no agent to converge
on, a direct record delete — so quota and placement reservations release
identically. Level-triggered like every sweep: marking `.absent` is idempotent,
so a sandbox the sweep cannot finish this tick is simply re-evaluated next
tick.

### Idle reclamation policy (STR-313, integration prerequisite STR-312)

`SandboxIdlePolicy` supplies disabled-default eligibility. Wire 69 distinguishes
explicit suspension from automatic intent and relays ordered, identity-bound
activity reports. The CP's `SANDBOX_IDLE_SUSPEND_ENABLED` switch defaults false;
the root agent must independently enable its policy. Nomination takes the sandbox
row lock, admits checkpoint quota, records system intent through `ResourceMutation`
and issues a durable, expiring token bound to generation, activity revision,
placement and the current PostgreSQL inventory session. User admission invalidates
that token; metadata, log and snapshot activity cancels automatic intent through
quota-admitted wake. Explicit stop and deletion keep their existing meanings.

STR-312 owns the entire journaled lifecycle. The STR-313 v5 adapter implements
prepare/query/release and CP-only admission validation for
`Agent.sandboxReconcileSuspend(_:automatic:fence:)`. Guest prepare atomically closes
command admission and freezes the workload cgroup while PID 1 remains responsive.
Operation IDs make lost replies recoverable; release-before-prepare creates a
cancellation tombstone. Unknown thaw keeps admission closed. STR-312 persists
intent before RPCs, validates capture, rechecks CP ownership before destruction,
and confirms release after rollback or identity-verified restore before exec.

Published/default guest artifacts use control protocol v6, which has no idle
policy. An explicit `idle-policy-v5` Cargo build advertises v5 only if its cgroup monitor is
available; peers are negotiated from the actual handshake. Initial positive
eligibility is restricted to no-NIC guests whose non-root workload processes are
fully contained in the monitored cgroup. CPU and I/O counters, runnable tasks,
sockets and active/anonymous execs count as activity. Networked, root/privileged,
unaccounted, unreadable and incomplete workloads remain unknown. No guest artifact
or deployment policy is published by this change.

Host sampling uses a monotonic idle/residency window; a guest cannot backdate the
first host observation. Replay, restart, reconnect, source changes and unknown
samples reset eligibility. Freshness is established by CP receipt time, not guest
wall clocks. Reports only nominate: the atomic guest gate, durable CP token and
STR-312 host generation/activity guard authorize destruction.

Idle TTL advances on API mutations, user log queries, exec admission and
owning-agent terminal exec evidence. `last_active_at` uses PostgreSQL time and
never moves backward. Pending exec admissions are persisted before session
minting and expire after 60 seconds; attachment makes the admission indefinite
until an authenticated owning-agent terminal event releases it. Interrupted or
orphaned admissions remain unknown across control-plane restart, not silently
idle. A v5 guest-started admission can be reconciled only by two ordered
current-owner proofs of no guest/host sessions or pending handshakes, acknowledging
the CP revision that recorded the start. Reports collected before dispatch cannot
clear it. Pending/unacknowledged admissions and CP log queries are excluded from
that reconciliation. Repeated terminal delivery does not extend TTL. Internal log followers and
ordinary detail polling do not count as user activity. User log queries hold a
durable active lease until completion; an interrupted query remains unknown across
replica restart rather than permitting cleanup midway through the request.

The expiry sweep locks and refreshes each candidate before rechecking expiry,
admissions and snapshot work, atomically with desired-absent intent and its system
attribution. Running/unmeasured guests refuse idle deletion. Stale candidates
cannot delete a sandbox touched by an intervening mutation. Terminal retention
keeps its independent status-change clock. The API exposes `lastActiveAt` and
`expiresAt`; the latter is an earliest idle deadline, not a promise of deletion
while activity is active or unknown.

Agent TOML settings are `sandbox_idle_suspend_enabled` (default false),
`sandbox_idle_seconds` (positive, default 300),
`sandbox_minimum_residency_seconds` (positive, default 60), and
`sandbox_idle_excluded_sandbox_ids` (UUID array). Invalid exclusions refuse
configuration. `sandbox_suspension_restore_timeout_seconds` (5...1200, default
1200) reaches the actual bounded STR-312 restore operation. Enabling the local
idle setting alone cannot bypass the CP switch, negotiated v5 guest or missing evidence.

Eligibility requires fresh, authoritative evidence of zero active sessions and
pending commands, no snapshot/restore work, full-snapshot backend support, and
known guest/network activity. Missing counters, unmeasured guest/network activity,
stale evidence, and invalid or future timestamps deny eligibility. Merely seeing
no API calls or no telemetry is not proof that a guest is idle. Minimum residency
starts again after restoration; it does not reset the independent idle TTL clock.

A lifecycle caller must recheck immediately before stopping the VMM, under the
same guard that admits guest commands. The policy compares sandbox identity,
agent incarnation, activity generation, last activity, and residency against the
checkpoint claim and checks current eligibility before guest prepare. After a proved guest freeze,
CP token ownership and unchanged host activity/generation authorize the destruction
commit; elapsed snapshot time is not workload activity. The evaluator is not a
lock: the lifecycle must make recheck and stop atomic with respect to admission,
or cancel and safely restore when admission wins. Restart/reconnect requires new
authoritative evidence; a persisted timestamp alone cannot authorize suspension.

The runtime combines pending handshakes registered before their first await,
established exec sessions, explicit user-stream observations, and guest/network
coverage. Internal log followers do not enter this evidence. An absent user-stream
count, queued control-plane command count, or guest/network proof is unknown,
never zero. Runtime handshakes alone do not prove that no command is waiting on
the control plane. Exec start and closure advance
local activity; the clock cannot move backward with an older observation. Snapshot,
restore, boot, and stop requests invalidate idle proofs. Reconnect clears proofs
and prepared claims, and a new runtime uses a new activity incarnation. Published
v4 and v6 guests remain ineligible; v5 no-NIC monitor coverage is negotiated explicitly.

`prepareIdleSuspension(sandboxId:policy:)` only prepares eligibility: it never
calls the runtime's suspend driver. Automatic suspension requires that claim at
entry and rechecks it immediately before STR-312's synchronous destruction commit.
A changed activity epoch, fresh user stream, unknown coverage, concurrent snapshot,
expired pre-prepare observation, or changed residency cancels the automatic capture through
STR-312's original-guest recovery path. Repeated quiet observations can refresh
freshness without invalidating the activity epoch. Unsupported runtimes return an
explicit unsupported-backend verdict through the protocol default.

The combined STR-312 lifecycle supplies desired/observed suspension, checkpoint
storage admission, retained storage/compute accounting, generation-aware restore,
and explicit opt-in stop/exec wake. STR-313 adds the wire-69 producer/consumer,
automatic provenance and durable admission fencing. Terminal retention keeps its
independent clock; automatic suspension does not itself reset idle TTL. A running
TTL candidate must first reach authoritative quiescence through this lifecycle;
unsupported or unknown running guests defer cleanup. Superseded idle checkpoint
cleanup belongs to STR-312 and must never delete user-created snapshots.
Real KVM RAM reclamation, full-snapshot continuity, failover/load and latency
acceptance still require VM validation; pure policy and transport tests do not
establish those properties.

- The warm-vs-cold boot-latency measurement on strato-dev (the
  `bootPath=warm|cold` / `bootMillis` boot logs are the measurement hook).
- Diff snapshots via `track_dirty_pages` plus a periodic auto-checkpoint
  policy, which would also let suspended sandboxes keep sharing the memory they
  started from (ADR 0019); snapshot retention policies
  beyond delete-time cleanup (#428). SwiftFirecracker should regain either API
  only when this end-to-end policy has a consumer for it.
- **Guest identity** (#496, design in [guest-identity](./guest-identity.md)):
  a SPIFFE Workload API socket inside the sandbox, served by strato-agent
  over a new control-protocol identity port (the design was written against a
  hypothetical v4; STR-104 took that number, so it lands as the version after
  whatever is current). Sandboxes are the ready half of
  that proposal — vsock and an in-house PID 1 are already here — and the
  fork case composes with the clone-safety policy, because identity arrives
  over a live channel rather than baked into the config drive.

## Non-goals

- Layer-level dedup or a snapshotter — the image cache holds flattened
  images only.
- Pre-booted warm pools — warm start restores per-image template snapshots
  instead.
- Volumes, disk hot-plug, or live migration for sandboxes.
- macOS agents — Firecracker is Linux/KVM-only; capability gating keeps them
  out of placement.

### Previews in the browser

A preview is a port shown at a web address. Setup is in
[Sandbox previews](../deployment/sandbox-previews.md), and the reasons for the
design are in [ADR 0022](../adr/0022-sandbox-previews-on-their-own-origin.md).

`SandboxPreviewListener` is an HTTP server beside the API's, on
`SANDBOX_PREVIEW_PORT`. It takes one request per connection:

1. It reads the head and finds the sandbox and port in the `Host`
   (`SandboxPreviewAddress`).
2. It checks the pass in the cookie or the `X-Strato-Preview-Token` header
   (`SandboxPreviewPass`: port, principal, credential, expiry, signed), then the
   permission `sandbox:exec` for that principal and credential. That answer is
   kept for 15 seconds, because a page load is dozens of requests.
3. It opens a sandbox stream, sends the head as `SandboxPreviewRewriting`
   changes it, and copies bytes both ways. The response's head is changed too,
   and its body is not looked at. Upgrades and streamed responses need nothing
   more.

A browser gets its cookie by way of Strato: a page load without one is sent to
`/sandboxes/open`, which signs the visitor in if needed, asks
`POST /api/sandboxes/:id/ports/:port/preview` for an address with a ticket that
is valid for a minute, and goes there. `/.strato/open` on the preview's host
exchanges the ticket for the cookie. Other paths under `/.strato/` are reserved.

Previews use at most half of a sandbox's 128 streams. Requests beyond that wait
their turn for up to 20 seconds, since a browser may ask for hundreds of modules
at once.

`CrossOriginRequestMiddleware` protects the API from pages in previews: with a
session cookie, anything but a plain read must come from Strato's own origin.
