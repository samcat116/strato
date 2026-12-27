# Storage Architecture

There are two independent storage layers, and they are easy to confuse:

- **Control-plane image storage** — where uploaded and imported image bytes
  live, behind the `ImageObjectStore` protocol. Covered directly below.
- **Agent-side disk storage** — how an agent turns a cached image into an
  attachable disk, behind the `StorageBackend` protocol. Covered from
  [Agent-side storage](#agent-side-storage) onward.

## Control-plane image storage

The control plane keeps image bytes behind `ImageObjectStore`
(`control-plane/Sources/App/Services/ImageObjectStore.swift`), chosen at
startup by `IMAGE_STORAGE_BACKEND`:

| Backend | Value | Where bytes go |
| --- | --- | --- |
| Filesystem (default) | `filesystem` | A local directory, `IMAGE_STORAGE_PATH` |
| S3-compatible | `s3` | Any S3 API implementation — AWS, MinIO, Garage, Ceph RGW, R2 |

Object keys are exactly the relative paths stored in
`ImageArtifact.storagePath`. New writes use
`{projectId}/{imageId}/{kind}/{objectId}/{filename}`, where `objectId` is fresh
for every upload and every fetch attempt; rows written before STR-368 keep
their recorded `{projectId}/{imageId}/{kind}/{filename}` key. Nothing derives a
key from a row, so both layouts coexist. Switching backends therefore needs no
database migration, only a copy of the bytes.

### Why agents still fetch through the control plane

Agents do **not** talk to the object store. They fetch from
`GET /api/projects/{p}/images/{i}/download`, and the control plane streams the
object through. Presigned bucket URLs would be one round trip cheaper, but:

- the download route is the single place artifact authentication lives:
  agents authenticate with their SPIFFE SVID over the Envoy mTLS listener
  (issue #493 retired the HMAC-signed URLs). You cannot put SVID RBAC on a
  presigned S3 URL.
- authorization is scoped to what each agent was handed (issue #562). Every
  point that emits download URLs to an agent — desired-state sync assembly for
  a VM placed on it, and a volume create it is asked to service — records a
  coordination grant (`imggrant:agent:{agentId}:image:{imageId}`, 30-minute
  TTL) as the URLs are produced, and the route serves an agent only images it
  holds a grant for. The TTL is the grace window: a placement revoked mid-pull
  does not fail a download already in flight, and each full desired-state fetch
  refreshes the grant while the placement stands. Sandbox images are unaffected — those
  pull from a registry with credentials minted into the sync, never through
  this route. Grant reads fail *open* when the coordination store cannot
  answer, so a Valkey outage degrades to the previous trust model instead of
  stalling every image pull in the fleet.
- bucket credentials never leave the control plane, and agents need no network
  route to the object store.

Per-node caching makes the extra hop cheap: `ImageCacheService` fetches a given
image once per agent (see [the host image cache](#the-host-image-cache)).

### Uploads stream

Both upload handlers (`POST .../images` and `POST .../images/{id}/artifacts`)
stream the multipart body into the store via `StreamingMultipartReceiver`
rather than buffering it. A 4 GiB image used to cost 4 GiB of control-plane
RAM before a byte was persisted. SHA-256 and size are computed over the bytes
as they pass, and the disk format is sniffed from the first few bytes, so
nothing has to re-read the finished object.

Because the object key must be known before the first byte is written, an
artifact upload has to name its `kind` up front: either as a `?kind=` query
parameter, or as a `kind` form field ordered ahead of the `file` part. Fields
that only affect the database row (`name`, `description`, `format`, …) may
appear anywhere in the body.

A write that fails part-way is never published — the filesystem backend stages
to a sibling path and publishes with `rename(2)`, and the S3 backend abandons
the multipart upload — so an agent can never fetch a truncated image. If the
control plane dies mid-upload the filesystem staging file is left behind;
opening a writer in that directory sweeps `.partial.*` siblings older than a
day, so abandoned bytes are reclaimed rather than accumulating unreferenced.

### URL imports, replacement and deletion

URL imports (`POST .../images` with a `sourceURL`, and
`POST .../images/{id}/artifacts/fetch`) are owned by a lease on the artifact
row, not by a task in one process (STR-367). A fetch worker *claims* the row by
writing its own token and `fetch_lease_expires_at`, renews the lease while
bytes flow, and makes every later write — progress, the `ready` publication,
an error — conditional on still holding its token. All lease arithmetic uses
PostgreSQL's `now()`.

- **Recovery.** Every replica's maintenance tick runs
  `ImageImportLease.recoverAbandoned`: an unfinished import with a lapsed lease,
  or one never claimed a minute after it was created, is dispatched again. The
  claim is a row-locked conditional update, so replicas racing on one import
  download it once. An import is claimed at most five times; after that the
  sweep fails it with an error that says so. Fetch errors (HTTP failures,
  checksum mismatch, validation) remain terminal at once; only interruptions
  are retried.
- **Fencing (STR-368).** Every upload and every fetch attempt writes to its own
  key, so a replaced or reclaimed worker can only ever produce bytes at a key
  the current row does not name. Before publishing, a worker renews its lease
  and refuses to publish within 30 seconds of its own (monotonic-clock)
  estimate of the lease end, which is always earlier than the database's. Its
  `ready` save matches only if it still holds the lease and the row still names
  its key; a worker that loses either deletes its own key and stands down.
- **Object published, row not ready.** A worker that dies between publishing
  and saving `ready` leaves a lapsed lease. The retry takes a fresh key,
  re-downloads and re-validates the bytes, and schedules the stray key for
  collection.

Deleting bytes is durable (STR-369). Deleting an artifact or an image, and
replacing an artifact, records an `image_object_deletions` intent in the same
transaction as the row change. The request makes one best-effort delete; the
intent is removed only when the store confirms it. Otherwise
`ImageObjectCleanup.sweep` (every replica, `FOR UPDATE SKIP LOCKED` claims)
retries with backoff from 30 seconds to an hour, indefinitely, logging an error
after five failures and exporting `strato_image_object_deletions_pending` and
`strato_image_object_deletions_failing`. When the bytes belong to an import
with a live lease, the intent is not due until that lease plus a minute has
passed, so a worker still finishing its write cannot recreate bytes after the
last attempt.

The API contract that follows: a successful `DELETE` means the database rows
are gone and byte removal is durably scheduled. The bytes are normally gone
before the response is sent; a failing object store delays their removal but
never loses it.

An S3 multipart upload abandoned by a process that died mid-transfer is not
tracked by either mechanism; configure the bucket's
`AbortIncompleteMultipartUpload` lifecycle rule to reclaim those parts.

### Configuration

`IMAGE_S3_BUCKET` is required when the backend is `s3`. Leave
`IMAGE_S3_ENDPOINT` empty for AWS; set it to e.g. `http://minio:9000` for a
self-hosted implementation, which is addressed path-style by default
(`IMAGE_S3_VIRTUAL_HOST_STYLE=true` switches to virtual-host addressing).
`IMAGE_S3_REGION` defaults to `us-east-1` and is still needed for request
signing even by implementations that ignore regions. Setting
`IMAGE_S3_ACCESS_KEY_ID` and `IMAGE_S3_SECRET_ACCESS_KEY` together uses static
credentials; leaving both unset falls back to the ambient credential chain
(IRSA, workload identity, instance role), which is preferable where available.
`IMAGE_S3_SESSION_TOKEN` is optional alongside static credentials.

Optional string and credential `IMAGE_S3_*` variables treat an empty value as
unset. `IMAGE_S3_VIRTUAL_HOST_STYLE` uses Swift Configuration's Boolean grammar
(`true`, `false`, `yes`, `no`, `1`, or `0`, case-insensitively); the Compose
template emits its explicit `false` default rather than an empty value.

No object store is bundled with either deployment path — you supply the bucket.

### Which backend to run

`deploy/compose` is single-host, so the filesystem backend on the
`image_storage` volume is the right default there.

**On Kubernetes, use `s3`.** The Helm chart mounts no persistent volume for
images, so the filesystem backend writes into the pod's ephemeral filesystem:
uploads are lost on restart, and with more than one replica (the chart ships an
HPA) each replica sees a different partial set — an agent can be handed a
download URL that whichever replica answers it has never heard of. The
filesystem default survives only so a single-replica install still starts.

## Agent-side storage

Agent-side storage is abstracted behind the `StorageBackend` protocol
(`agent/Sources/StratoAgentCore/StorageBackend.swift`) — the storage
counterpart of `HypervisorService` (compute) and `NetworkServiceProtocol`
(networking). Everything that turns images and empty space into attachable
disks goes through it: volume create/delete/resize, snapshots, clones, info
queries, and image materialization.

The first implementation is `FileSystemStorageBackend`: qemu-img operating on
a local directory. Future backends (LVM, Ceph RBD, ZFS, raw-file layouts for
Virtualization.framework) implement the same protocol and can realize
`createVolumeFromImage`/`cloneVolume` efficiently — backing files, reflinks,
COW snapshots — instead of full copies.
[ADR 0002](../adr/0002-ceph-for-distributed-block-storage.md) has since
chosen Ceph/RBD per site as the distributed backend (see
[distributed-storage](./distributed-storage.md)).

## Key design points

### Disk attachments as a sum type

Operations that produce a disk return one exhaustive `DiskAttachment` value:
`.file(path:format:)`, `.blockDevice(path:)`, or
`.rbd(pool:image:user:monHosts:)`. The filesystem backend produces `.file`
today. Libvirt renders a distinct file, block, or RBD source; Firecracker opens
file and block-device paths and refuses native RBD, which a future Ceph backend
must first map through krbd.

The value crosses wire v51 intact. `ObservedVolumeState` is its source, the
control plane stores it as JSON on `VolumeReplica`, and `VolumeSpec` echoes it
back to the VM's agent. The control plane never derives or repurposes a path,
and driver code no longer infers a file format from a filename.

### QEMU block-device policy

Each volume has a requested `blockMode`, and each QEMU agent reports the exact
`AppliedBlockDevicePolicy` it selected for the concrete attachment. The two are
kept separate because a request is not proof that the host can realize it:

| Requested mode | Libvirt driver attributes | Intended use |
| --- | --- | --- |
| `conservative` | No `cache` or `io` override | Historical cache and AIO behavior; the default until benchmarks justify changing it |
| `direct` | `cache='none' io='io_uring'`, only after a live probe succeeds | Avoid duplicating the guest cache in the host page cache |
| `cachedShared` | `cache='writeback'` | Read-mostly images whose backing pages are genuinely shared between guests |

Discard and multiqueue are independent of the cache mode. A QEMU disk gets
`discard='unmap' detect_zeroes='unmap'` only when its storage backend confirms
safe deallocation. Its virtio-blk queue count is the assigned vCPU count
clamped to `1...256`; the project's libvirt 11.5 floor covers those XML
attributes. Firecracker receives none of this QEMU policy.

QEMU itself supports a virtio-blk `rotation_rate=1` device property, but
libvirt currently rejects the domain `rotation_rate` attribute on a `virtio`
disk. The `qemu:override` escape hatch applies only to initial device creation,
not hot-plug, so it cannot satisfy the cold/hot consistency requirement.
Strato therefore omits this unsupported XML, reports `nonRotational: false`,
and includes the libvirt limitation in `fallbackReason`. This must remain
fail-closed until libvirt has one supported representation that works for both
paths.

The filesystem backend probes the attachment immediately before cold boot or
hot attach. It punches a hole in a temporary sibling file to prove that the
backing filesystem can deallocate ranges, then opens the actual, still-
unattached image read-only with `qemu-img bench -i io_uring -t none`. That one
open checks the installed QEMU, kernel io_uring support, image format, file,
and filesystem together. Failure does not fail the VM: the agent omits the
unsupported attributes, logs the reason, and reports it in
`appliedBlockPolicy.fallbackReason`.

Native RBD advertises discard because unmap is a librbd operation. It does not
claim the probed POSIX `cache=none`/io_uring path: QEMU's RBD driver has its own
asynchronous I/O implementation, so a `direct` request currently falls back
with that reason. RBD volumes are raw-only. For local storage, raw sparse files
can release host extents directly, while qcow2 must first release guest data
clusters through its metadata; both still depend on the host filesystem's
hole-punch behavior. Discard support means the request reached a safe
deallocation path, not that a particular storage system promises immediate
physical-byte accounting.

These modes do not relax write-ordering. Strato never emits `cache='unsafe'`;
guests and applications must still issue flushes or `fsync` at their normal
durability boundaries. `cachedShared` is not a promise that pages are shared:
the current filesystem image-materialization path makes independent copies,
so it benefits cross-VM density only after a backing-file or reflink layout
actually gives the guests common host pages. Writable golden images should use
an overlay and retain the base read-only.

The applied policy is persisted in the VM manifest and used by the same disk
renderer for cold boot and hot attach. Re-adoption preserves it across an agent
restart. A missing manifest policy stays unknown until the agent reads the
installed disk attributes from libvirt. This recovers an interrupted hot attach
without inventing conservative settings or changing the running disk. The control plane stores non-null reports but
does not erase one when an older agent is silent; current agents report an
explicit inactive policy after detach. The detach request retains the observed
attachment owner until that host acknowledges the detach, so storage-only
replicas cannot clear its active policy.

The benchmark and live-validation gate is documented in
[QEMU block policy validation](../operations/qemu-block-policy-benchmark.md).
Neither optimized cache mode should become the default without results from
that matrix.

### One image-materialization path

`materializeDisk(at:from:format:)` is the single image → disk path, used by:

- `LibvirtService` for boot disks (`<vmStoragePath>/<vmId>/disk.qcow2`),
- `FirecrackerService` for root drives (`<vmStoragePath>/<vmId>/rootfs.raw`),
- `createVolumeFromImage` for image-backed volumes.

It inspects the cached image with `qemu-img info` and converts with
`qemu-img convert` when the source format differs from the requested one, so
a qcow2 cloud image really becomes a raw rootfs for Firecracker (previously
the qcow2 bytes were copied verbatim to `rootfs.ext4`, producing an
unbootable guest). Materialization writes to a staging path and publishes via
atomic rename, so the final path never holds a half-written disk; that makes
the operation safely idempotent — an existing disk at the target path is
reused.

### Inspection reads through the image lock

Every read of an image's metadata — `volumeInfo`, and the format detection
behind materialization, cloning and snapshot copies — goes through one
`qemu-img info` helper, and that helper passes `-U` (force-share).

A running QEMU holds a write lock on every image it has open, so without `-U`
the query fails outright against any image a live guest has open (STR-193).
Resize is where that was reachable: both the size probe and the grow
precheck inspect the volume, so a grow against an attached volume degraded
with `Volume info query failed` before it ever reached the guard below that
was supposed to decide the question. Snapshotting and cloning an attached
volume would have failed in the same helper, but the control plane refuses
both at admission for their own reasons, so they never got that far.

`-U` belongs on that call and no other. It is safe on inspection precisely
because inspection is read-only; the worst case is reading a field a
concurrent writer is mid-update on. On a mutating invocation (`create`,
`convert`, `resize`) the lock is doing real work, and forcing it there is
exactly the "rewrite qcow2 metadata underneath a live guest" failure the grow
guard exists to prevent. The snapshot and clone copies are `convert`s for the
same reason: reading a volume a live guest is writing would produce a torn
copy, and the lock is what refuses it.

### Deleting a VM removes its directory whole

A materialized boot disk has no volume row, so nothing in the volume lifecycle
reclaims it; the hypervisor driver's delete does, by removing
`<vmStoragePath>/<vmId>` recursively (`VMDirectoryLayout.removeDirectory`)
once the hypervisor session is torn down. Everything the VM owns on the host
lives there — boot disk, cloud-init ISO, UEFI varstore, sockets — and removing
the directory rather than a list of known
filenames is deliberate: the earlier file-by-file cleanup grew one unlink per
feature and never included the boot disk, leaking it on every delete. Attached
volumes are unaffected: they live under `volume_storage_path` and are reclaimed
by `deleteVolume`. Sandboxes already tore their directory and jail chroot down
this way.

### The host image cache

Downloaded image artifacts are cached on the host by `ImageCacheService`
(`agent/Sources/StratoAgentCore/ImageCacheService.swift`) under
`image_cache_dir` (default `/var/cache/strato/images`), laid out as
`{projectId}/{imageId}/[{artifactKind}/]{filename}`. Repeat launches of the
same image verify the cached file's SHA-256 against the control plane's
checksum and skip the download entirely; downloads are staged and published
by atomic rename, so the cache never holds partial bytes. Concurrent requests
for the same entry are collapsed into one download by a `SingleFlight` lane
keyed on the destination path, so two workloads placed together against a cold
image share a download instead of racing to publish it. Materialization
always copies/converts out of the cache — cached files are never used as
qcow2 backing files — so evicting an entry can't break an existing VM.

Untrusted qcow2 image imports pass a shared structural gate at upload, artifact
upload, and URL ingestion, and independently at both filesystem and Ceph agent
import before the first `qemu-img` invocation. Agents copy imports into private
scratch and validate those exact bytes, so a concurrent cache publication cannot
replace the validated input. Upload validation runs before object publication,
including same-name artifact replacements. The bounded first-cluster parser
rejects backing-file references, external data flags/header extensions, and
truncated or unsupported header structures. Same-format copying remains available
after this check. Owned volume and snapshot chains retain their backing files;
the gate applies only to untrusted imported artifacts.

The cache is bounded by `image_cache_max_size_gb` (unset = unbounded): before
each download, least-recently-used image directories are evicted (shared
`DiskCacheLRU` helper in `StratoAgentCore`) until the cache plus the incoming
artifact fits the budget. Cache hits refresh an image's last-use time, and
images used within the last 30 minutes are never evicted — a VM create that
is still copying an image out of the cache can briefly hold it over budget.
The sandbox rootfs cache applies the same budget mechanism via
`sandbox_image_cache_max_size_gb` (see `sandboxes.md`).

On a Ceph pool only the first volume made from an image reads it from this
cache. The others are clones of one copy in the pool, see
[Images on RBD](distributed-storage.md#images-on-rbd).

### The agent owns path layout

Volume placement is decided by the storage backend:

```
<volumeStoragePath>/<volumeId>/volume.<format>
<volumeStoragePath>/<volumeId>/snapshots/<snapshotId>.qcow2
```

The volume root is the agent's `volume_storage_dir` config key (default
`/var/lib/strato/volumes` on Linux), so a non-root agent can point it at a
directory it can write.

`<volumeStoragePath>/.scratch` holds images while the agent downloads, checks and
converts them, also for Ceph pools. It needs room for the image as downloaded
and, for a Ceph pool, unpacked. The system's temporary directory isn't used,
because many distributions, such as Ubuntu 26.04, keep `/tmp` in memory. The agent
empties the directory when it starts.

The control plane never derives storage layout. Since volumes became desired
state (STR-148), a disk attachment originates in exactly one direction: the
agent reports it on `ObservedVolumeState` and the control plane stores what it
is told. `DesiredVolumeState` still works from ids alone; when the control plane
assembles the attached VM, `VolumeSpec` echoes the stored attachment verbatim.
That is what makes a create whose report was lost recoverable without turning
an RBD identity into a path-shaped hint.

Presence means *complete*. Every write path stages into `<name>.partial` and
publishes with a rename inside the same directory, so `listVolumes` — the
agent's presence set for reconciliation — can answer "does this volume exist?"
with "the published file is there". Without that, a truncated disk from an
interrupted `qemu-img create` would read as a converged volume; with it, the
directory a crashed create left behind reports as absent and the next sync
re-drives it.

And an *empty* inventory means empty. `listVolumes` distinguishes a store that
does not exist yet — the ordinary state of a fresh host, and genuinely no
volumes — from one that exists but cannot be read or is not a directory, which
throws. The distinction is load-bearing because an empty inventory is
authoritative to everything downstream: the reconciler would plan a create for
every volume the sync wants, over bytes almost certainly still on disk, and the
observed report's full-list semantics would confirm deletions that never
happened. An agent that cannot answer reports `volumes: nil` and converges no
volumes that round, which costs one sync and nothing else.

A child that disappears while Foundation is enumerating the store is not an
unreadable store. `listVolumes` recognizes an underlying `ENOENT` (including
Darwin's Cocoa 256 wrapper) and retries the authoritative scan once after the
concurrent teardown; permission, I/O, descriptor-exhaustion, and repeated
enumeration failures still throw.

### Volumes are desired state

A volume's lifecycle runs on the reconciliation loop, not on RPCs (ADR 0001
stage 5). The control plane writes what it wants — the volume exists, at this
size, in this format, attached here — bumps a per-volume generation, and
returns `202 Accepted`; the agent converges and reports back, and the volume's
`conditions` are what say a mutation finished. Six imperative messages
(`volume_create/delete/attach/detach/resize/clone`) were deleted in wire v31,
and the `volume_info` read followed in v32 (STR-149) with no replacement: the
control plane answers from the observed report and its own columns. The two
snapshot verbs went at v33 (see below), so no volume frame is left at all.

What the agent gains from the move is what the imperative handlers uniquely
lacked: retry with a per-generation attempt cap, per-volume serial lanes, a
`waitingOnDependency` classification for work blocked on something else in the
same sync, and convergence that survives an agent restart because it is
re-derived from the filesystem rather than remembered.

**Resize is grow-only, and no longer detach-only** (STR-19). The old rule
refused an attached volume outright, because the only path the agent had was
`qemu-img resize` — which the image lock refuses on a file a running hypervisor
holds open, so the guard was load-bearing rather than merely cautious. The API
no longer pre-judges it: the desired size converges, and whether it is reached
online or offline is the agent's call, since only the agent knows whether a
process holds the image. A *shrink* stays refused at both ends — `400` from the
endpoint, a permanent convergence failure at the agent — because truncating a
guest's filesystem is not something a retry makes safe. That one grow-only rule
is also what refuses an attached shrink; there is no separate guard.

Two caveats belong to the caller rather than to the control plane. No agent has
an online grow path yet, so growing a volume attached to a *running* guest is
accepted and then degrades — the agent refuses it (see below). And growing the
block device never grows what is on it: guest-side rescan and filesystem
expansion (`resize2fs`, `xfs_growfs`, or the Windows equivalent) stay the
user's job.

Concretely, an attached grow is **refused by the agent** rather than attempted.
`volumeReconcileResize` looks up the volume's recorded attachment and grows the
image only when the owning VM is confirmed `.shutdown`; anything else —
running, paused, or a status the agent cannot read — is a convergence failure
naming the VM, so the control plane degrades the volume with something an
operator can act on.

That refusal is **blocked, not permanent** (STR-199), and the distinction is
the whole value of naming a remedy. Classified permanent, the refusal exhausted
the generation's attempt budget on its first try: an operator who read "stop the
guest, or detach" and did it got nothing, because no later sync re-drove the
grow. The volume sat short of a size nothing had withdrawn until someone asked
for a *different* one. A `blocked` failure is reported exactly like a permanent
one — the reason has to reach a person — but burns no attempt, so every
level-triggered sync retries and the grow lands the moment the guest stops.
Nobody re-asks; the desired size was never in doubt.

The two are still distinct classifications, because most permanent failures
name no remedy that a retry would notice. A shrink is permanent: no state of
the host makes truncating a filesystem safe.

Both halves of the remedy have to be reachable for any of this to be true, and
the *detach* half was not. `volumeSteps` planned the grow before it looked at
the attachment, so a volume detached while a grow was outstanding got `.resize`
— refused — as its only step, forever, and the detach that would have lifted
the refusal was never planned. A desired **removal** of an attachment now
outranks a pending grow; an attachment that is merely *moving* keeps the
original order, since there the resize really does have to land before the slot
changes underneath it.

The refusal is a check rather than a hope, and that distinction is the point.
Left to itself, `qemu-img resize` on an open image is turned back by the image
lock — but `locking=auto` gives up *quietly* wherever OFD locks do not work,
NFS being the case to worry about, and on such a pool the resize would not fail:
it would rewrite qcow2 metadata underneath a running guest. Deferring to the
lock would make correctness a property of the filesystem. This is also what
makes "the agent decides online vs offline" true rather than aspirational —
until there is an online grow path, the agent's decision is *no*.

A volume attached to a stopped VM does grow, which the old detach-only rule
refused outright.

**A volume reports the size it has, not just the size it was asked for**
(STR-199, wire v38). `Volume.size` is desired state — a resize answers `202` and
converges, so it moves when the mutation is accepted — and until `sizeBytes`
joined `ObservedVolumeState` it was also the only size the API could report. A
volume whose grow the agent had refused therefore answered with the size it had
*failed* to reach, which reads exactly like a grow that worked. The observed
size lands in `observed_size_bytes` and surfaces as `observedSize` alongside
`size`, so a grow still outstanding is legible as `1 GiB → 3 GiB` rather than
silently as `3 GiB`.

The original argument against the field — a `qemu-img info` subprocess per
volume per report — expired on its own: the planner needs the same number to
decide whether a grow is outstanding, so the agent already computes and caches
one per volume, and reporting it adds no work. Absence is read the way the
applied I/O ceilings are: nil is "this agent said nothing" (a pre-v38 agent, or
a probe that could not read the image), never zero, and never a licence to
clear what a previous report recorded.

Deletion is the same finalizer dance VMs use. A `DELETE` does not remove the
row: it marks the volume absent, stamps `agent.absent`, and the row survives
until the agent's full-list report *omits* the volume — which is the only thing
that confirms the data is gone. A delete against an agent that cannot confirm
(offline, or below wire v31) force-clears the token instead, because a dead
agent must not make its volumes undeletable.

### Attachment is desired state, realized live or in the domain definition

An attachment is a fact the control plane records on the volume
(`vm_id`/`device_name`/`boot_order`/`readonly`) and the agent realizes. The
agent writes the attachment into the VM's manifest entry first, then asks the
driver to attach. Record-first is deliberate: a crash between the two
re-drives an idempotent attach on the next sync, whereas the other order
would leave a plugged device nothing remembers. How the attach lands depends
on the target VM:

- **domain defined on this host** — libvirt attaches with
  `VIR_DOMAIN_AFFECT_LIVE | _CONFIG` (config-only when the guest is shut
  off), so the disk reaches the running guest *and* the persistent domain
  definition in one call; the next boot reads that definition, so there is no
  separate spawn-configuration bookkeeping to keep in step. The attach is
  idempotent by volume serial — a redelivered sync finds the serial already
  in the domain and does nothing — and the guest device name is chosen from
  the domain's own device inventory, never trusted from the control-plane
  label. One fixed budget applies: a domain's spare PCIe root ports are
  reserved when it is defined (STR-192), so a live attach with no free port
  fails with guidance rather than succeeding on retry.
- **not created on this host yet** — the record *is* the realization:
  `createVM` builds the domain's disk set from the manifest, so the disk
  lands when the VM does. A missing VM is classified as waiting on a
  dependency, so it burns no attempt and retries on the next sync — only
  ever a race, since the control plane emits an attachment only for a VM
  placed on this agent.

The observed attachment is read from that durable record, not from a live
device query, for the same reason: a VM that is not defined yet has no
device list.

The record-first shape is also what fixed a live bug in the deleted
process-QEMU driver, whose spawn path treated `VMSpec.volumes` as a
*fallback* it never reached — a hot-plugged disk silently disappeared at the
guest's next power cycle while the control plane still called the volume
attached. The libvirt driver closes that class of bug structurally: a device
attached live is written to the definition in the same call.

### Snapshots

On the filesystem backend a snapshot is an **independent, flattened qcow2
copy** of the volume (`qemu-img convert -O qcow2`), published atomically at
`<volumeId>/snapshots/<snapshotId>.qcow2` (STR-375). The source format is
detected per volume rather than assumed, so raw volumes snapshot correctly.

A snapshot has to keep its capture-time bytes for its whole lifetime. Earlier
builds wrote an empty qcow2 overlay backed by the volume instead, and that
could not: once the volume was attached and written again, every block the
overlay had not overridden read through to the new data. A copy shares no
backing chain with the volume or with the image the volume came from, so
writing the volume, deleting a sibling snapshot, or retrying a published
capture cannot change it. The cost is a read and write of the volume's
allocated data at capture, refused up front when that footprint does not fit
on the filesystem, the same trade a clone makes. Reflink copies on XFS or
btrfs would make that near-free and remain future work.

They are **desired artifacts** since ADR 0001 stage 8 (wire v33): a snapshot is
its own converging, finalizable resource with a generation, an agent, and a
finalizer that keeps its row alive until that agent's report omits it. See
[Snapshots and checkpoints as desired artifacts](#snapshots-and-checkpoints-as-desired-artifacts)
below for what that means across all three families.

One consequence is worth naming here, because it removed a borrowed status: a
volume no longer passes through `snapshotting`. The status existed only to
represent something happening *to* the volume that had nowhere else to live;
with the snapshot as its own resource, there is nothing to borrow and nothing
to restore on a failure path.

**In a `local` pool, only detached volumes can be snapshotted** (issue #747). A
Ceph pool has no such rule; see
[Snapshots and backup](distributed-storage.md#snapshots-and-backup). A local copy read while a
guest writes the volume is torn, and unlike a clone, capture holds no VM lane
that would stop the guest starting mid-copy. The control plane rejects a
snapshot of an attached volume with `409` (`Volume.canSnapshot(in:)`), and the agent refuses any capture whose entry still
names an attached VM in `DesiredSnapshotCapture.attachedVMId` — which matters
more now than it did as an RPC guard, because a level-triggered entry outlives
the request that made it and the volume may have been attached since.

Cloning a local volume is a `qemu-img convert` of its file, so a guest writing
the source mid-copy would tear it too. An attached source is accepted only while
its VM is shut down, and the agent holds that VM's lane for the whole copy.

This replaces the fs-freeze quiescing added in issue #563: freezing the guest
around overlay creation produced an application-consistency *signal* for a
snapshot that captured nothing, which is worse than refusing. A real live
snapshot in a local pool remains future work: it would switch the guest's active layer onto
the overlay (a libvirt external disk snapshot), and needs the volume's
`storagePath`, the VM manifest, and snapshot deletion to follow the resulting
backing chain. (The QGA freeze/thaw plumbing this section used to point at
went with the process-QEMU driver in STR-136; a future implementation would
drive quiescing through libvirt, which owns the guest-agent channel.)

### Restoring a volume from a snapshot

`POST /api/volumes/:id/snapshots/:snapshotId/restore` replaces a volume's data
with the snapshot's, in both pool modes (STR-12). It needs `volume:restore` on
the volume. The snapshot stays, and so do the volume's other snapshots. What was
written since the snapshot is lost, unless another snapshot holds it.

A restore is an edge, like a VM reboot: the volume is `available` before and
after. So it is a counter, `restore_generation`, beside the snapshot's id
(`DesiredVolumeState.restore`). The agent stores the last count it applied beside
the data: in `<volumeId>/.restored-generation` for a `local` volume, in the image
metadata of an RBD image. It restores when the wanted count is higher, and
reports the stored count. Only that report completes the request.

- **The VM must be shut down.** The API answers `409` otherwise, and the agent
  holds the VM's lane for the whole restore. If somebody starts the VM meanwhile,
  the start waits. It also waits after a failed restore, until one succeeds: the
  data may be a mix of old and restored.
- **The size stays.** A volume that grew since the snapshot keeps its size, with
  empty space at the end.
- **A snapshot that is being restored can't be deleted**, and a volume can't be
  restored while a snapshot or clone of it is being made.
- **A `local` restore writes a new file** and renames it over the volume, so it
  needs free space for a second copy, and one that is cut short changes nothing.
  It is refused for a volume that holds
  [full-VM checkpoints](#full-vm-checkpoints), which live inside the replaced file.
- **The agent must offer** `storage/volume-restore-v1`. An older one would ignore
  the request, so the API refuses it.

### Exporting a snapshot to object storage

`POST /api/volumes/:id/snapshots/:snapshotId/export` asks for a copy of the
snapshot in the control plane's object store (`ImageObjectStore`: S3 or a
directory), in both pool modes (STR-12,
[ADR 0021](../adr/0021-export-volume-snapshots-as-rbd-diffs.md)). It needs
`volume:export` on the volume. The snapshot's `exportedAt` is set once the copy
is complete, and `POST /api/volumes` with `sourceSnapshotId` then makes a volume
from it in any pool of the project. That needs `volume:clone` on the snapshot's
volume, and neither the old host nor the old cluster.

- **Files.** The agent uploads the snapshot as files of about 256 MiB, each a
  complete `rbd diff v1` stream. Empty ranges are left out.
  `volume_snapshot_export_parts` records the size and SHA-256 that the control
  plane computed, and an agent checks both after a download.
- **Attempts.** Each try has its own ID, and the export counts only when a try
  is closed with all its files. The first file of a new try removes the files of
  the last one. Each file extends the deadline, so an export may take as long
  as it needs while it makes progress.
- **Limits on an agent.** The files of a try come in order and one at a time.
  Before the control plane stores one, it deletes those it replaces and allows
  only what is left of the volume's size plus an eighth and 16 MiB. So a
  compromised agent can't fill the object store by starting over. A file that is
  stored but never recorded, because the control plane stopped in between, is
  deleted after 13 hours.
- **Incremental exports.** In a Ceph pool, an export holds the difference to the
  volume's newest earlier snapshot with a complete export. Every fifteenth is a
  whole one. An export that others build on outlives its snapshot
  (`snapshot_id` is null then), and so does one that a volume is still being
  made from. `VolumeSnapshotExportService.sweep` deletes it afterwards.
- **Quota.** An export reserves the volume's size when it is asked for, and is
  charged for its files once it is complete.
- **Lifetime.** Deleting the snapshot or its volume deletes the export. It
  protects from losing a host or a cluster, not from a mistaken deletion.
- **The agent must offer** `storage/volume-snapshot-export-v1`, for the export and
  for the volume made from it. The API refuses an older one.

A volume made from an export has `source_export_id` until an agent reports it as
present. Only an agent that this volume is placed on may read the files, and
only until then.

### Full-VM checkpoints

Volume snapshots above are disk-only. A **checkpoint** (issue #564) captures
guest RAM, device state, and disks at one consistent point — the primitive
behind "save this VM and bring it back exactly as it was" — and lives at
`POST/GET/DELETE /api/vms/:id/snapshots` plus `.../restore`, in the
`vm_snapshots` table.

The mechanism is a libvirt **system checkpoint** (`DomainSnapshotXML`,
STR-134): one `domainSnapshotCreateXML` call whose document names the tag and
no disks — naming none lets libvirt capture every disk it can, which is the
selection the old QMP-driven capture spent its rules arriving at. The state
goes into an *internal* snapshot of the VM's own qcow2 disks, tagged
`strato-<snapshotId>`, so there is no separate state file to track: the agent
re-derives the tag from the ids on every call, which makes delete idempotent,
and a create whose reply was lost is confirmed by asking the daemon whether
the tag exists rather than failing every retry. Guest RAM is included only
when the domain is running — libvirt rejects a memory snapshot of an inactive
one, where the checkpoint is the disks alone.

Consequences of "internal to the disks":

- **Every writable disk must be qcow2.** A writable raw volume cannot hold
  internal snapshot state, so the capture fails rather than freezing part of
  the machine — restoring memory alongside disks that ran on would produce a
  machine whose halves disagree. This includes **every Ceph RBD volume**,
  which is a raw image. The API refuses such a checkpoint with `409` and
  names each blocking volume (`VMCheckpointEligibility`); read-only volumes
  do not count, because libvirt leaves them out of the snapshot. The agent
  checks the live domain again before the capture, since a volume can be
  attached in between, and degrades the checkpoint at once with the same
  reason instead of retrying libvirt's refusal until the budget runs out
  ([ADR 0012](../adr/0012-refuse-checkpoints-on-non-qcow2-disks.md), STR-161).
- **The UEFI variable store is included**, and that is a host precondition,
  not an accident: libvirt refuses internal snapshots of a pflash-firmware VM
  unless the varstore can hold one, so `DomainXMLBuilder` emits a **qcow2**
  NVRAM varstore (STR-130/STR-188) and `LibvirtProbe.minimumVersion` gates
  `.qemu` on libvirt ≥ 11.5, where the modern snapshot job API landed.
- **Checkpoints do not move between hosts.** Restore is pinned to the agent
  that took it (`VMSnapshot.agentId`). Off-node export — either shared storage
  (#352/#353) or an object-storage copy like sandboxes got in #428 — is the
  follow-up.

Restore is `domainRevertToSnapshot` with the running flag: reverting a
`SHUTOFF` domain to a system checkpoint starts it, so the VM only has to
*exist* on the agent, not be running. After an agent restart the desired-state
sync re-defines a stopped VM's domain (its disks, and the checkpoint inside
them, never left the host) and the restore reverts that, which is what makes
checkpoint → stop → restart-agent → restore work with no extra machinery.
Delete works on a **stopped** VM too — libvirt removes an internal snapshot
through the disks rather than through a live monitor — so a delete no longer
waits for the operator to start the VM again.

Quota counts only the machine state (`VMSnapshot.size`), not the disks — those
are already charged under the VM, and an internal snapshot does not copy them.

One old operational hazard is *gone* with the libvirt driver and worth
recording as such: a checkpoint no longer occupies the VM's QMP stats monitor
for the duration of the job, because there is no agent-owned monitor at all —
balloon/guest-memory stats come from libvirt's own `domainMemoryStats`, so
metrics keep flowing during a capture.

A second is gone as of STR-150 in the same way. A checkpoint
used to occupy the VM's one pending operation slot, so a large one could block
start/stop/delete on that VM for up to half an hour with no feedback beyond a
bare `409`. A checkpoint is its own resource now, with its own generation and
its own budget; it contends with the VM's lifecycle only for the agent's
per-VM serial lane, which is real mutual exclusion for the duration of the
capture rather than a half-hour API lockout.

### Snapshots and checkpoints as desired artifacts

All three artifact families — volume snapshots, full-VM checkpoints, and
sandbox snapshots — run on the reconciliation loop since ADR 0001 stage 8
(STR-150, wire v33). The header this replaced claimed a checkpoint "is an
action rather than a state"; that is true of the verb and false of the result.
**"Checkpoint C exists for VM V" is a durable artifact** with an identity, a
footprint and a host, which an agent can enumerate, diff and converge on.

What changes, uniformly:

- **Capture and delete answer `202`** with `{resource, targetGeneration,
  mutationId}`; the client polls the artifact's own `conditions`, where
  `converged` and a `degraded` naming the target generation are mutually
  exclusive. A delete's success is the artifact's absence, so it polls the
  operations façade with `mutationId` instead — the rule everywhere else in
  ADR 0001. The façade also keeps a failure the `conditions` have since dropped
  (STR-460).
- **The row outlives the delete.** It goes only once the owning agent's
  full-list report omits the artifact, which is the only thing that confirms
  the bytes are gone. A delete against an agent that cannot confirm (offline,
  or below v33) force-clears the token, because a dead agent must not make its
  checkpoints undeletable.
- **The captured metadata comes back on the observed report** — footprint,
  QEMU/Firecracker version, device nodes, fork layout, CPU template. As an RPC
  reply it was delivered once, so both old paths had to treat a dropped socket
  as a protocol error and mark a checkpoint that in fact existed `.error`.
- **A capture never re-runs.** It is a *create strategy* read only while the
  artifact is absent from the host — the property that makes it safe for a
  level-triggered sync to carry an instruction that pauses a live guest.
- **Statuses are purely observed.** `creating`/`ready`/`available`/`error` are
  derived by `ObservedStateApplier` from what the agent reports about the
  bytes; the control plane writes none of them.
- **The storage quota is re-checked when the real footprint arrives.**
  Admission reserves an *estimate* — a checkpoint's memory grant, a sandbox's
  guest RAM — and the agent's report replaces it with a number that can be much
  larger (a sandbox snapshot adds vmstate and, without reflink support, a full
  rootfs copy). If that puts an enabled quota over its limit the artifact is
  deleted and its `errorMessage` names the quota, which is the pre-conversion
  contract kept deliberately: tolerating the overage instead would silently
  turn a quota into a suggestion. Volume snapshots *do* draw on the pool
  (STR-181) but skip this check, because their reported figure is re-measured on
  every report rather than settled once at capture — see "Volumes and the storage
  quota" below.

The agent keeps a durable record of what it captured
(`SnapshotRecordStore`, `<vmStoragePath>/snapshot-records.json`), for the
reason `VMManifestStore` exists: a Firecracker checkpoint's fork-layout version
and CPU template are not recoverable from its files at all, and enumerating
qcow2 internal snapshots costs a subprocess per VM per report. It inherits the
same caveat — an artifact deleted out of band reports present until something
tries to use it — which is affordable because every backend's deletion is
idempotent. A record file that cannot be *read* makes the agent report
`snapshots: nil`, never an empty list: an empty inventory is authoritative
downstream and would reap every checkpoint row the control plane holds.

#### Retention

Durable artifact objects need an end, which fire-and-forget RPCs never raised —
the `Job.ttlSecondsAfterFinished` lesson ADR 0001 names as a cost of this
stage. Every artifact carries an optional absolute `expires_at`, resolved at
creation from a per-request `ttlSeconds` or the fleet default
(`SNAPSHOT_DEFAULT_TTL_SECONDS`, unset by default, so an upgrade changes
nothing until an operator opts in); `ttlSeconds: 0` keeps one forever,
overriding the default.

`SnapshotRetentionSweep` is a cluster-singleton pass that marks expired
artifacts absent down the same path an operator's `DELETE` takes — quota
release, the audit trail and the tombstone dance all come for free — attributed
to the `system` actor, the sandbox expiry sweep's arrangement. Absolute rather
than relative, because a TTL re-evaluated against "now" on each pass drifts
with every restart and an artifact whose expiry keeps moving never expires.

Count-based retention ("keep the last N per parent") is deliberately not
implemented: it needs a per-parent ordering a delete has to re-evaluate
transactionally, and the interesting failure — a snapshot deleted out from
under a fork that depends on it — is one the sandbox lineage guard already
refuses (and which the sweep shares, so a clock is refused for exactly the
reasons a human is). Time is enough to bound the leak.

### I/O ceilings

A volume carries an optional pair of absolute I/O ceilings — `iopsTotal` and
`bpsTotal` — set at create or replaced through `POST /api/volumes/:id/io-limits`
(STR-19). Quotas cap *capacity*; these cap *rate*, which is what stops one
tenant's guest saturating a shared spindle for everyone else on the host.

Total-only, deliberately. QEMU and libvirt can both express read/write splits,
burst allowances and bucket sizes; none of them has a caller yet, and one knob
per dimension is the version that can be explained in a UI. The wire type can
grow optional members later without a version bump.

The endpoint is a **full replacement**: an omitted field clears that cap, and an
empty body removes both. Zero is refused with `400` rather than read as
unlimited — QEMU spells unlimited as zero, so accepting it would make a typo
indistinguishable from a deliberate removal, on the one setting where that
difference is "this tenant is capped" versus "this tenant is not".

The ceilings travel on `DesiredVolumeState.ioLimits` (wire v35) and come back on
`ObservedVolumeState.ioLimits` as an **echo of what the agent actually applied**,
recorded separately from what was requested. A QEMU agent advertises the
additive `supportsVolumeIOLimits` capability (wire v60); absence is fail-closed.
Creating, attaching, or adding a cap is rejected before it can target an agent
that did not advertise support. Firecracker does not advertise the capability.

The QEMU path writes `<iotune>` into the libvirt domain definition at cold boot
and hot attach. A later change uses `virDomainSetBlockIoTune` with both live and
config flags when the domain is running, so raising, lowering, or clearing a
ceiling takes effect without a reboot and also survives the next one. The agent
then reads the values back with `virDomainGetBlockIoTune`; only that readback is
echoed as `ObservedVolumeState.ioLimits`. The VM manifest also stores the desired
limits, which preserves them through agent restart and adoption. Reattachment
and placement on another compatible QEMU agent rebuild the same domain XML.

The echo's nil rule is load-bearing: nil means *"this agent does not report
applied limits"*, never *"the caps were removed"*. An agent reporting an
explicitly uncapped disk sends a present-but-empty value instead. The control
plane preserves the last applied columns for operator history but refuses to
advance a capped volume's observed generation without a current echo. Therefore
`conditions.converged` cannot report success from desired state alone.

For an end-to-end enforcement check, run `fio` against the attached volume for
at least 60 seconds after a 10-second ramp (`direct=1`, one job, and a working
set larger than guest memory). Test IOPS and bandwidth separately. The measured
steady-state total must not exceed the configured ceiling by more than 10%; no
minimum is asserted because the backing store may be slower than the ceiling.
Repeat after raising and lowering each limit while the VM remains running, then
after an agent restart and a VM reboot.

### Volume placement across agents

Volumes are host-local. `VolumeService.selectAndReserveVolumeAgent` places a
volume on an online, QEMU-capable agent whose committed disk availability can
hold the requested virtual size. It atomically reserves that capacity in the
coordination store, so concurrent sparse-volume creates cannot all spend the
same advertised bytes. Attachment requires the VM's agent to reach the
volume's data — for a local pool, the same agent that holds it.

Placement is a committed database fact *before* any sync can carry the volume,
because sync assembly finds a volume through its replica row. When eligible
hosts exist, create selects and reserves one before acceptance and commits that
replica in the same transaction as the volume. A fleet with eligible hosts but
insufficient committed disk therefore returns `409` before a volume row is
created. A create made while no eligible agent exists retains the established
asynchronous behavior: it is accepted, then degraded with that reason.

Wire v60 separates the two local-disk quantities that sparse images made easy
to conflate. `availableDisk` is provisioned availability (`total - committed`)
and is the placement/admission input. `physicalFreeDisk` is the live filesystem
free-byte observation used for operational utilization. Local volume virtual
sizes and the worst-case size of local snapshot copies are committed;
Ceph-backed volumes are not charged to the agent's local filesystem.
The current allocation ratio is explicitly 1:1. A site-scoped ratio can widen
that bound at this placement seam when controlled overcommit is introduced;
physical headroom remains a separate pressure signal either way.

The wire-version filter is the one placement gate here that refuses rather than
degrades: with the imperative volume frames gone, a volume on a pre-v31 agent
could never be created. Both constraints — same agent, QEMU-capable — stay
enforced synchronously at accept time, so a bad attach is a `400` now rather
than a `202` that degrades a minute later.

Attachment is also contained by project: a volume may only be attached to a VM
in its own project, and a cross-project attempt is refused with `400` even when
the caller holds `attach` on the volume and `update` on the VM. Permission on
both sides is not enough — a caller with rights in two projects would otherwise
move a volume's data across the boundary silently, leaving the storage quota
attributed to the volume's project while the workload consuming it lived in
another. This is the same containment VM create applies to networks and
security groups.

### Volumes and the storage quota

Volumes, their snapshots and their clones draw on `ResourceQuota.maxStorage`
(STR-181). Until then they drew on nothing, which made the one storage object a
caller could create directly, repeatedly, at up to 256 TiB a time
(`Volume.maxSizeGB`) the only one nobody counted — and the failure was host-wide
rather than tenant-wide, because `qemu-img create` is sparse: an over-provisioned
volume succeeds instantly and the bytes arrive later, on a filesystem shared with
every other guest's disk on that node.

The blocker was scoping, not accounting. `QuotaScope.predicate` is one SQL
fragment over `project_id` **and** `environment`, shared by every aggregate so
all of them measure the same rows, and neither table had an environment. Both
carry one now, resolved from the creating request against its project exactly as
a VM's is (omitted takes the project's default) and denormalized onto the
snapshot the way `VMSnapshot` and `SandboxSnapshot` already denormalize theirs.
On upgrade, an attached volume is backfilled from its consuming VM, its existing
snapshots follow that resolved volume environment, and only unattached storage
falls back to the project's default.

What each object is charged:

| Object | Admitted against | Charged |
| -- | -- | -- |
| Volume, clone | requested `size`; any larger materialized source size before attachment | desired `size` |
| Resize | the **delta** | the new `size` |
| Volume snapshot | the parent volume's **whole** size | the parent volume's **whole** size |

A volume is charged its desired `size`, not raw `observed_size_bytes`. Normally
that is the size it asked for. Before an image-backed or cloned volume enters a
VM, attachment requires the agent's materialized virtual size and atomically
admits any delta above the request; on success, desired `size` rises to that
floor. The other mismatch is an outstanding grow, and a grow the agent refused
is blocked rather than withdrawn — it lands the moment the guest stops, with no
API call in between to admit it. Charging that smaller observed size would make
a pending grow free.

For a snapshot, `size` is the parent volume's size at capture. A copy cannot
be larger than the volume it was taken from, so that is the bound, and both
admitting and continuing to reserve against it mean the pool can absorb the
snapshot whatever its footprint. (The bound dates from overlay snapshots, which
could grow after capture; see STR-375.) `observed_size_bytes` exposes the
snapshot's actual allocated footprint for observability and billing; it does
not release quota capacity.

Two things this deliberately does not do:

- **No auto-delete.** The post-capture re-check that deletes an over-quota
  artifact (above) stays off for volume snapshots. The parent-sized reservation
  already protects admission, while an overlay's reported footprint never stops
  moving; arming deletion on it would re-run the check every report and destroy
  snapshots because their volume diverged.
- **No charge for a VM's boot disk twice.** For a volume whose `storage_path`
  equals a VM's `disk_path`, even after detachment clears the mutable `vm_id`,
  the `volumes` term deducts the bytes already reserved by `SUM(vms.disk)`.
  Growth above that legacy VM size remains charged, while the compatibility row
  stays out of `volume_count`. Only the rows `MigrateVMDisksToVolumes` backfilled
  can match; nothing since inserts a volume for a VM's boot disk. Without the
  deduction, an upgraded deployment would double every legacy VM's disk. The
  path identity follows the agent's own rule:
  `LibvirtService.resolveDisks` dedupes the pair by path into a single disk.

The enabling migration recomputes both `volume_count` and the complete
`reserved_storage` cache for existing quotas. Without that recount, list/detail
responses would keep showing the pre-upgrade storage reservation until an
unrelated create, resize, delete or quota update happened to trigger a resync.

### Ceph pools: quota is not capacity

On a Ceph pool the table above still holds, and that is deliberate (STR-163).
RBD images are thin and clones consume only their own writes, so provisioned
bytes overstate what a project really uses. They stay the quota basis anyway:
they are the predictable number for a tenant, and charging actual COW
consumption would make one tenant's bill depend on how other tenants' data
diverges. A Ceph volume snapshot also keeps its parent-sized charge (Sam,
2026-12-17), even though `rbd snap create` costs almost nothing at capture and
the snapshot only grows toward that size as the volume diverges. The one copy of
an image that a pool's volumes are cloned from is charged to nobody.

Quota passing no longer implies the cluster has room. `CephCapacityAdmission`
is a second, independent check on every new storage commitment in a Ceph pool:
data volume create, VM boot volume, clone, grow, and snapshot. It reads the
cluster's last observed raw usage (`CephCluster.capacityBytes`/`usedBytes`, from
`ceph df`) and refuses with `409` once usage reaches 85%, Ceph's default
`nearfull_ratio`, leaving the band up to the default `full_ratio` (95%) for
existing thin volumes to keep growing into. The check compares a ratio rather
than adding the request's provisioned size, because a new thin image costs the
cluster nothing when it is created.

A cluster with no observation, or one older than 15 minutes, is admitted
without the check. Ceph itself still stops writes at `full_ratio`, so a stalled
observer degrades to the behavior from before this check rather than blocking
every Ceph create. The storage controller of a cluster that Strato runs reports
the observation. For a cluster that an operator connected, one agent of the site
looks at it every minute with the observer keyring (`ExternalCephObserver`,
STR-158).

In a cluster that Strato runs, a project's pool also refuses new storage while its
state is `preparing`: the storage controller hasn't told the cluster about the
project's identity yet.

The two numbers are surfaced separately. Quota cards label storage as
provisioned. The site's Ceph cluster read (`GET /api/sites/{id}/ceph-cluster`)
carries a `capacity` assessment with the observed bytes, and a project's
storage-pool list carries only whether each Ceph pool is admitting new storage,
since the byte counts describe a cluster shared with other projects.

`ResourceQuota` also gained an optional `max_volumes` count limit. Optional where
`max_vms` and `max_sandboxes` are required, because the only plausible backfill
was `max_vms` and it is the wrong one: a deployment that gives each VM a data
disk or two has more volumes than VMs, and would come out of the upgrade refusing
creates against a limit nobody chose. Unset means no count limit; `maxStorage`
remains the ceiling that protects the host.

Release is the reap, not the request. A `DELETE` leaves the row in place until
the agent confirms the bytes are gone, so `Volume.reap` recounts after the row
goes — one call covering the volume's snapshots too, since their rows cascade
with it and release recomputes rather than decrements.

### The attachment itself

The desired attachment is stored across five columns on `volumes` — `vm_id`,
`device_name`, `boot_order`, `readonly`, `attached_agent_id` — which the
sync projects into `DesiredVolumeAttachment`. `VolumeAttachmentService` owns
every transition so they cannot disagree (STR-129):

- **Claiming** happens inside the mutation's own transaction, under a per-VM
  Postgres advisory lock — the same idiom `IPAMService` uses for address
  allocation — so the read-allocate-write behind an auto-generated `disk<N>`
  serializes across replicas. A unique index on `(vm_id, device_name)`,
  matching the NIC tables, is the backstop; `(vm_id, boot_order)` has one too,
  so no two disks on a VM sit at one priority.
- **Every transition bumps the generation and none writes `status`.** The
  agent drops a desired entry no newer than the one it applied, so a cleared
  attachment without a bump would leave the disk plugged in forever; `status`
  moves only when the agent reports what it observed.
- **Device names are validated at the boundary** (`VolumeDeviceName` in
  `StratoShared`): they become hypervisor object ids, so a name outside
  `[A-Za-z0-9][A-Za-z0-9._-]{0,31}` is refused with `400` rather than
  surfacing later as an opaque hot-plug rejection. `VolumeSpec` carries the
  validated type, so a spec cannot express an illegal one.
- **Detach resolves the disk by volume id, never by device name.** The agent
  registers a hot-plugged disk under `vol-<volume-id>` (`QEMUDiskIdentity`);
  a device name is a per-VM label, and resolving by one is what made a
  duplicate able to unplug the wrong disk from a running guest.
- **Deleting a VM releases its volumes** inside the delete transaction: the
  volume outlives the VM and its data is intact on the agent. `volumes.vm_id`
  is `ON DELETE RESTRICT`, so a delete path that forgets fails loudly instead
  of leaving the row naming a device on a VM that no longer exists. The
  stranded-attachment sweep releases any such row it still finds, which is
  what covers a replica still running an older build mid-rollout.

### Pools and replicas (data model)

Every `Volume` belongs to a `StoragePool` with mode `local` or `ceph`.
Local pools use `filesystem` backing and a `memberAgentIds` eligibility list:
an empty list allows any otherwise eligible agent. The migration-seeded
`default` local pool is unrestricted. Each host-local copy has a
`VolumeReplica` row recording its agent, disk attachment, health, and
reconciliation generation. While attached, `Volume.attachedAgentId` records
the agent running the attachment.

Ceph pools use their site and fresh Ceph-client health to select eligible
agents; local member lists do not restrict them. RBD data is shared, so Ceph
volumes have a control-plane execution owner rather than host-local replica
rows. Durability belongs to the external Ceph pool, not a Strato replication
factor.

The abandoned `replicated` mode, `zfs` backing, and replication factor field
are removed by a forward migration. It locks the pool table and refuses to
upgrade if an existing row uses an unsupported mode or backing. Operators
must resolve those rows explicitly; the migration never converts them to
local pools or makes their data eligible for placement.

## Future work

- Backing-file/reflink instantiation for image-backed volumes and clones
  (the protocol already expresses these as driver operations).
- Image metadata (architecture, artifact kinds, per-hypervisor
  compatibility) is tracked separately in issue #214.

## Storage and provisioning subprocess budgets

`SubprocessRunner` carries a `SubprocessBudget` into the production
`ProcessRunner` watchdog and combined stdout/stderr ceiling (STR-325). Outer
stage cancellation alone cannot stop a subprocess wait. The policy is:

| Command family | Runtime ceiling | Captured output ceiling |
| --- | --- | --- |
| qemu-img inspection/bench, hole punch, RBD inspection | 30 seconds | 1 MiB combined |
| qemu-img create/resize, RBD metadata/map/unmap, virsh secret operations | 120 seconds | 1 MiB combined |
| UEFI varstore inspection/conversion | 30 seconds | 1 MiB combined |
| NoCloud ISO generation | 120 seconds | 1 MiB combined |
| Image conversion/import, ext4 population, update archive extraction | 300 seconds plus one second per MiB, capped at 24 hours | 1 MiB combined |
| Remote RBD copy/flatten with unknown size | 1 hour | 1 MiB combined |
| Staged updater binary `--version` | 30 seconds | 64 KiB combined |

The image-work allowance assumes a conservative 1 MiB/s plus setup time.
Conversion uses inspected virtual image size, ext4 uses planned filesystem
size, and raw import/archive extraction use source file length. Unknown sizes
use the one-hour allowance. These are finite operational ceilings, not a
throughput guarantee. SIGTERM escalates to SIGKILL after two seconds, with
bounded pipe draining and exit observation even when descendants retain file
descriptors. An output abort stops both drains promptly instead of waiting for
an image operation's long runtime ceiling.

Timeout and output aborts remain transient errors. They do not prove that all
child descendants stopped using files, so disk/varstore retries use unique
staging and retain aborted output and private prepared image inputs. Updater
aborts retain their unique workspace and cannot swap the live binary. NoCloud
keeps its existing `.building` ownership refusal. Sandbox ext4 staging and RBD
mutations persist building markers before launch; RBD markers are scoped to
the image coordinates the command touches. Firecracker's kernel RBD mapping
also records a durable refusal before map, because an aborted map may already
have created a device without reporting its path. This refusal survives restart
and covers both access modes and credential choices for the same image.
Kernel-map recovery requires confirming the map process stopped, inspecting
`rbd device list`, and verifying/recovering the exact cluster/pool/namespace/image
device before removing its marker; process exit does not unmap a kernel device.
An unconfirmed abort leaves
it in place and later reuse is blocked. Recovery requires establishing that
the builder/remote operation has stopped before removing the retained staging
or marker. Neither age nor expiry authorizes automatic cleanup. Normal command
completion retains the existing cleanup behavior. NoCloud also preserves its
existing conservative refusal after generic generator exceptions.
