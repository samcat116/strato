# Storage Architecture

Strato has two independent storage layers:

- **Control-plane image storage** holds uploaded and imported image bytes, behind the
  `ImageObjectStore` protocol.
- **Agent-side disk storage** turns images and empty space into attachable disks, behind the
  `StorageBackend` protocol. It starts at [Agent-side storage](#agent-side-storage).

This page covers both, then volumes, attachments, snapshots, checkpoints, quotas, and storage
pools. To run a Ceph cluster, see [Ceph storage](../deployment/ceph.md).

## Control-plane image storage

The control plane keeps image bytes behind `ImageObjectStore`
(`control-plane/Sources/App/Services/ImageObjectStore.swift`), chosen at startup by
`IMAGE_STORAGE_BACKEND`:

| Backend | Value | Where bytes go |
| --- | --- | --- |
| Filesystem (default) | `filesystem` | A local directory, `IMAGE_STORAGE_PATH` |
| S3-compatible | `s3` | Any S3 API implementation: AWS, MinIO, Garage, Ceph RGW, R2 |

Object keys are the relative paths stored in `ImageArtifact.storagePath`. Writes use
`{projectId}/{imageId}/{kind}/{objectId}/{filename}`, where `objectId` is new for every upload and
every fetch attempt. Nothing derives a key from a row, so a row with a key in another layout
(`{projectId}/{imageId}/{kind}/{filename}`) keeps working, and switching backends needs only a copy
of the bytes, not a database migration.

### Configuration

| Variable | Default | Meaning |
| --- | --- | --- |
| `IMAGE_STORAGE_BACKEND` | `filesystem` | `filesystem` or `s3` |
| `IMAGE_STORAGE_PATH` | `/var/lib/strato/images` on Linux | Directory for the filesystem backend |
| `IMAGE_S3_BUCKET` | | Required for `s3` |
| `IMAGE_S3_ENDPOINT` | empty (AWS) | For example `http://minio:9000`. A custom endpoint is addressed path-style |
| `IMAGE_S3_VIRTUAL_HOST_STYLE` | `false` | `true` switches a custom endpoint to virtual-host addressing |
| `IMAGE_S3_REGION` | `us-east-1` | Needed for request signing even where regions are ignored |
| `IMAGE_S3_ACCESS_KEY_ID`, `IMAGE_S3_SECRET_ACCESS_KEY` | unset | Set both for static credentials. Unset uses the ambient chain (IRSA, workload identity, instance role), which is preferable where available |
| `IMAGE_S3_SESSION_TOKEN` | unset | Optional with static credentials |

An empty string or credential variable counts as unset. `IMAGE_S3_VIRTUAL_HOST_STYLE` accepts
`true`, `false`, `yes`, `no`, `1`, or `0`, case-insensitively.

No object store is bundled with either deployment path; you supply the bucket.

### Which backend to run

- **Compose** is single-host, so the filesystem backend on the `image_storage` volume is the right
  default.
- **Kubernetes: use `s3`.** The Helm chart mounts no persistent volume for images, so the
  filesystem backend writes to the pod's ephemeral filesystem. Uploads are lost on restart, and
  with more than one replica each replica sees a different set of images.

### Agents fetch through the control plane

Agents do not talk to the object store. They fetch from
`GET /api/projects/{p}/images/{i}/download`, and the control plane streams the object through.

- **Authentication.** Agents authenticate with their SPIFFE SVID over the Envoy mTLS listener. A
  presigned bucket URL could not carry that.
- **Authorization.** Whenever the control plane hands an agent download URLs (in desired state for
  a VM placed on it, or for a volume it is asked to create), it records a coordination grant,
  `imggrant:agent:{agentId}:image:{imageId}`, with a 30-minute TTL. The route serves an agent only
  images it holds a grant for. Each full desired-state fetch refreshes the grant, and the TTL lets
  a download in flight finish after a placement is revoked. Grant reads fail open when the
  coordination store cannot answer, so a Valkey outage does not stall image pulls.
- **Isolation.** Bucket credentials never leave the control plane, and agents need no route to the
  object store.

Sandbox images do not use this route; agents pull them from a registry with credentials delivered
in desired state. The [host image cache](#the-host-image-cache) fetches a given image once per
agent.

### Uploads

`POST .../images` and `POST .../images/{id}/artifacts` stream the multipart body into the store
(`StreamingMultipartReceiver`) without buffering it. SHA-256 and size are computed as the bytes
pass, and the disk format is detected from the first bytes.

The object key must be known before the first byte is written, so an artifact upload names its
`kind` up front: as a `?kind=` query parameter, or as a `kind` form field ordered before the `file`
part. Fields that only affect the database row (`name`, `description`, `format`, …) may appear
anywhere.

A write that fails part-way is never published. The filesystem backend stages to a sibling path
and publishes with `rename(2)`; the S3 backend abandons the multipart upload. Opening a writer in a
directory removes `.partial.*` staging files older than a day.

### URL imports

URL imports (`POST .../images` with a `sourceURL`, and `POST .../images/{id}/artifacts/fetch`) are
owned by a lease on the artifact row, not by a task in one process. A fetch worker claims the row
by writing its token and `fetch_lease_expires_at`, renews the lease while bytes flow, and makes
every later write (progress, `ready`, an error) conditional on still holding its token. Lease
arithmetic uses PostgreSQL's `now()`.

- **Recovery.** Every replica's maintenance tick runs `ImageImportLease.recoverAbandoned`. An
  unfinished import whose lease lapsed, or one never claimed a minute after it was created, is
  dispatched again. The claim is a row-locked conditional update, so racing replicas download once.
  An import is claimed at most five times; then it fails with an error that says so. Fetch errors
  (HTTP failure, checksum mismatch, validation) are terminal at once; only interruptions are
  retried.
- **Fencing.** Every attempt writes to its own key. Before publishing, a worker renews its lease
  and refuses to publish within 30 seconds of its own monotonic-clock estimate of the lease end.
  Its `ready` save matches only if it still holds the lease and the row still names its key. A
  worker that loses either deletes its own key and stops.
- **Object published, row not ready.** A worker that dies between the two leaves a lapsed lease.
  The retry takes a new key, downloads and validates again, and schedules the stray key for
  deletion.

### Deleting image bytes

Deleting an artifact or an image, or replacing an artifact, records an `image_object_deletions`
intent in the same transaction as the row change. The request makes one best-effort delete, and
the intent is removed only when the store confirms it.

- `ImageObjectCleanup.sweep` runs on every replica (`FOR UPDATE SKIP LOCKED` claims) and retries
  with backoff from 30 seconds to an hour, indefinitely. It logs an error after five failures.
- Metrics: `strato_image_object_deletions_pending` and `strato_image_object_deletions_failing`.
- When the bytes belong to an import with a live lease, the intent is not due until that lease plus
  a minute has passed, so a worker that is still writing cannot recreate them afterwards.

A successful `DELETE` therefore means the rows are gone and byte removal is durably scheduled. The
bytes are normally gone before the response; a failing object store delays their removal but never
loses it.

An S3 multipart upload abandoned by a process that died is not tracked. Configure the bucket's
`AbortIncompleteMultipartUpload` lifecycle rule to reclaim those parts.

## Agent-side storage

Everything on an agent that turns images and empty space into attachable disks goes through the
`StorageBackend` protocol (`agent/Sources/StratoAgentCore/StorageBackend.swift`): volume create,
delete, resize, snapshots, clones, restore, export, and image import.

| Backend | Pool mode | How |
| --- | --- | --- |
| `FileSystemStorageBackend` | `local` | `qemu-img` on a directory of the host |
| `CephRBDStorageBackend` | `ceph` | `rbd` against the site's Ceph cluster, in the project's namespace |

`StorageBackendRegistry` picks the backend that desired state names. Ceph clients are cached per
cluster and project credential and replaced when connection or keyring material changes.

### Disk attachments

An operation that produces a disk returns one `DiskAttachment` value: `.file(path:format:)`,
`.blockDevice(path:)`, or `.rbd(…)`. The filesystem backend produces `.file`, the Ceph backend
`.rbd`. Libvirt renders a file, block, or RBD source. Firecracker opens file and block-device
paths, so the agent maps an RBD image through krbd for it.

The agent reports the attachment on `ObservedVolumeState`, the control plane stores it as JSON on
`VolumeReplica`, and `VolumeSpec` returns it unchanged to the VM's agent. The control plane never
derives a path, and drivers never infer a format from a filename.

### Local layout

```
<volume_storage_dir>/<volumeId>/volume.<format>
<volume_storage_dir>/<volumeId>/snapshots/<snapshotId>.qcow2
<volume_storage_dir>/.scratch/
```

`volume_storage_dir` defaults to `/var/lib/strato/volumes` on Linux.

- **Presence means complete.** Every write stages into `<name>.partial` and publishes with a
  rename in the same directory. `listVolumes`, the agent's presence set for reconciliation,
  therefore reports a volume only when its published file exists; a create that crashed reports as
  absent and the next sync runs it again.
- **An empty inventory means empty.** A store that does not exist yet has no volumes. A store that
  exists but cannot be read makes `listVolumes` throw; the agent then reports `volumes: nil` and
  converges no volumes that round. An empty list would be authoritative: the reconciler would
  recreate every volume and the control plane would confirm deletions that never happened. A child
  that disappears during the scan (`ENOENT`) causes one retry of the scan, not a failure.
- **`.scratch`** holds images while the agent downloads, checks, and converts them, for Ceph pools
  too. It needs room for the image as downloaded and, for a Ceph pool, unpacked. The agent empties
  it at start. The system temporary directory is not used, because many distributions keep `/tmp`
  in memory.

### Images become volumes

A VM's boot disk is a managed boot volume, `boot-<vmId>`, created with the VM from its image and
deleted with it. Its format is qcow2 for a QEMU VM in a `local` pool and raw otherwise. Data
volumes can be made from an image the same way.

- **Local pools.** `createVolumeFromImage` inspects the cached image with `qemu-img info` and
  converts it with `qemu-img convert` when its format differs from the requested one. It writes to
  a staging path and publishes with a rename, so an existing disk at the target is reused and the
  operation is idempotent.
- **Ceph pools.** The image is written to the pool once, as an image base, and every volume made
  from it is a copy-on-write clone of the base's `strato-base` snapshot. Create time does not
  depend on the image's size, and a clone stores only its own writes.
  - A base belongs to one storage pool and one image artifact (`ceph_image_bases`). The first
    volume made from the artifact creates it, on an agent that offers
    `storage/ceph-image-base-v1`. Volumes wait for the base without using up an attempt.
  - Nothing depends on a base. If its import fails or no agent can do it, each volume imports the
    image itself, and the next new volume retries the base.
  - Deleting an image never fails because of clones. The agent renames a base that still has
    clones to `strato-retired-<base id>` and removes it after the last clone is deleted.
  - Removing a project's access to a pool first removes its bases, and answers `409` while an agent
    is at it.
  - Bases are charged to no quota and appear in no list.

### The host image cache

`ImageCacheService` (`agent/Sources/StratoAgentCore/ImageCacheService.swift`) caches downloaded
image artifacts under `image_cache_dir` (default `/var/cache/strato/images`), laid out as
`{projectId}/{imageId}/[{artifactKind}/]{filename}`. It serves `local` pools, the one import into
each Ceph pool, and Firecracker kernel and initramfs artifacts.

- A cached file is verified against the control plane's SHA-256, and a match skips the download.
- Downloads are staged and published by rename, so the cache never holds partial bytes.
- Concurrent requests for one entry share one download (`SingleFlight`, keyed on the destination
  path).
- Volumes are always copied or converted out of the cache. A cached file is never a qcow2 backing
  file, so evicting an entry cannot break a VM.

`image_cache_max_size_gb` bounds the cache (unset means unbounded). Before each download the agent
evicts least-recently-used image directories until the cache plus the incoming artifact fits.
Images used in the last 30 minutes are never evicted, so the cache can briefly exceed its budget.
The sandbox rootfs cache uses the same mechanism with `sandbox_image_cache_max_size_gb`
(see [sandboxes](./sandboxes.md)).

### Untrusted qcow2 images

An imported qcow2 image passes one structural check at upload, artifact upload, and URL import on
the control plane, and again on the agent before the first `qemu-img` call, for both backends. The
check reads a bounded part of the first cluster and rejects backing-file references, external data
files, and truncated or unsupported headers. Agents copy an import into private scratch and
validate those exact bytes, so a concurrent cache publication cannot replace the validated input.
Upload validation runs before the object is published.

The check applies to imported artifacts only. Volumes and snapshots that Strato owns keep their
backing files.

### Inspecting an image in use

Every read of image metadata (`volumeInfo`, and the format detection behind import, clone, and
snapshot) goes through one `qemu-img info` helper that passes `-U` (force-share). A running QEMU
holds a write lock on its images, so without `-U` the query would fail for any attached volume.

`-U` is used for inspection only. `create`, `convert`, and `resize` respect the lock, which is what
stops them from changing or copying a disk that a guest is writing.

### A VM's directory

`<vm_storage_dir>/<vmId>` holds what a VM owns on its host besides its volumes: the cloud-init ISO,
the UEFI variable store, and sockets. Deleting a VM removes that directory recursively
(`VMDirectoryLayout.removeDirectory`) after the hypervisor session is torn down. Volumes live under
`volume_storage_dir` and are removed by `deleteVolume`.

### QEMU block-device policy

Each volume has a requested `blockMode`, and each QEMU agent reports the `AppliedBlockDevicePolicy`
it selected for the attachment. They are separate because a request does not prove that the host
can realize it.

| Requested mode | Libvirt driver attributes | Use |
| --- | --- | --- |
| `conservative` (default) | No `cache` or `io` override | QEMU and libvirt defaults |
| `direct` | `cache='none' io='io_uring'`, only after a live probe succeeds | Avoid a second copy of the guest's cache in the host page cache |
| `cachedShared` | `cache='writeback'` | Read-mostly images whose host pages really are shared between guests |

- **Discard.** A disk gets `discard='unmap' detect_zeroes='unmap'` only when its backend confirms a
  safe deallocation path. Discard support does not promise immediate physical-byte accounting.
- **Queues.** The virtio-blk queue count is the VM's vCPU count, clamped to 1–256.
- **Rotation rate.** Libvirt rejects `rotation_rate` on a virtio disk, so the agent omits it,
  reports `nonRotational: false`, and gives the reason in `fallbackReason`.
- **Durability.** No mode relaxes write ordering. Strato never emits `cache='unsafe'`; guests must
  still flush at their normal boundaries.
- **Firecracker** receives none of this policy.

The filesystem backend probes the attachment immediately before cold boot or hot attach. It
punches a hole in a temporary sibling file, then opens the still-unattached image read-only with
`qemu-img bench -i io_uring -t none`. A failed probe does not fail the VM: the agent omits the
unsupported attributes, logs the reason, and reports it in `appliedBlockPolicy.fallbackReason`.

RBD volumes are raw only. Native RBD advertises discard, because unmap is a librbd operation. A
`direct` request on RBD falls back with a reason, because QEMU's RBD driver has its own
asynchronous I/O. The reason is the same for a boot disk, a hot-attached disk and a policy read back from
the domain. For a local disk whose policy was read back, it only says that the disk isn't in direct mode:
the probe needs an image that no VM has open.

`cachedShared` shares nothing by itself: a local volume made from an image is an independent copy,
so guests have no common host pages.

The applied policy is stored in the VM manifest and used by one disk renderer for cold boot and
hot attach, and it survives an agent restart. If the manifest has none, the policy is unknown until
the agent reads the installed disk attributes from libvirt. The control plane keeps the last
reported policy when a report carries none; agents report an explicit inactive policy after
detach. A detach keeps the observed attachment owner until that host acknowledges it.

Neither `direct` nor `cachedShared` is validated as a default; the
[benchmark runbook](https://github.com/samcat116/strato/blob/main/docs/internal/validation/qemu-block-policy-benchmark.md)
describes the test matrix.

## Volumes

### Volumes are desired state

A volume's lifecycle runs on the reconciliation loop. The control plane records what it wants (the
volume exists, at this size, in this format, attached here), increments the volume's generation,
and returns `202 Accepted`. The agent converges and reports back, and the volume's `conditions`
say when a mutation finished. There are no imperative volume messages: reads are answered from the
observed report and the control plane's own columns.

The agent retries with a per-generation attempt cap, serializes work per volume, classifies work
that waits on something else in the same sync as `waitingOnDependency`, and derives its state from
storage after a restart.

**Deletion** uses a finalizer. `DELETE` marks the volume absent and stamps `agent.absent`; the row
stays until the agent's full-list report omits the volume, which is the only confirmation that the
data is gone. If the agent is offline, the delete clears the finalizer instead, so a dead agent
cannot make its volumes undeletable.

### Resize

Resize is grow-only.

- **Shrink** is refused: `400` from the API, and a permanent convergence failure on the agent.
- **A detached volume, or one attached to a stopped VM,** grows.
- **A volume attached to a running or paused VM** is accepted and then blocked. The agent grows
  the image only when the owning VM is confirmed shut down. Otherwise it reports a `blocked`
  failure that names the VM. A blocked failure uses up no attempt, so every sync retries, and the
  grow lands when the guest stops or the volume is detached. The agent checks the VM's state
  itself and does not rely on QEMU's image lock, which gives up silently on filesystems such as
  NFS.
- **Detach wins over a pending grow.** A desired removal of an attachment is planned before the
  grow. An attachment that is moving keeps the grow first.
- **The guest's filesystem is the user's job.** Growing the block device does not grow what is on
  it (`resize2fs`, `xfs_growfs`, or the Windows equivalent).

`Volume.size` is the desired size. The size the agent measured is in `observed_size_bytes` and
appears as `observedSize` next to `size`, so an outstanding grow reads as `1 GiB → 3 GiB`. A
report without a size never clears the last one.

### Attachment

An attachment is five columns on `volumes`: `vm_id`, `device_name`, `boot_order`, `readonly`, and
`attached_agent_id`. Desired state carries them as `DesiredVolumeAttachment`.
`VolumeAttachmentService` owns every transition:

- **Claiming** happens in the mutation's transaction under a per-VM PostgreSQL advisory lock, so
  allocating an automatic `disk<N>` name is serialized across replicas. Unique indexes on
  `(vm_id, device_name)` and `(vm_id, boot_order)` back it up.
- **Every transition increments the generation, and none writes `status`.** `status` changes only
  when the agent reports.
- **Device names are validated** (`VolumeDeviceName` in `StratoShared`). They become hypervisor
  object ids, so a name outside `[A-Za-z0-9][A-Za-z0-9._-]{0,31}` gets `400`.
- **Detach resolves the disk by volume id,** never by device name. The agent registers a
  hot-plugged disk as `vol-<volume-id>` (`QEMUDiskIdentity`).
- **Deleting a VM releases its data volumes** in the delete transaction and deletes its boot
  volume. `volumes.vm_id` is `ON DELETE RESTRICT`, and a sweep releases any attachment that still
  names a VM that is gone.
- **Same project only.** A volume attaches only to a VM in its own project; anything else gets
  `400`, whatever permissions the caller holds. Otherwise the storage quota would stay with one
  project while another used the data.
- **Same reach.** The VM's agent must be able to reach the volume's data: for a `local` pool, it
  is the agent that holds the volume. This and the QEMU requirement are checked when the request
  is accepted, and a violation gets `400`.

On the agent, the attachment is written to the VM's manifest entry first and then realized, so a
crash between the two repeats an idempotent attach on the next sync:

- **The domain is defined on this host.** Libvirt attaches with
  `VIR_DOMAIN_AFFECT_LIVE | VIR_DOMAIN_AFFECT_CONFIG` (config only when the guest is shut off), so
  the disk reaches the running guest and the persistent definition in one call. The attach is
  idempotent by volume serial, and the guest device name comes from the domain's own device
  inventory. A domain's spare PCIe root ports are fixed when it is defined, so a live attach with
  no free port fails with guidance.
- **The VM is not created on this host yet.** `createVM` builds the domain's disks from the
  manifest, so the disk arrives with the VM. Until then the attach waits on a dependency and uses
  up no attempt.

The observed attachment is read from the manifest record, not from a live device query.

### I/O ceilings

A volume can carry two absolute ceilings, `iopsTotal` and `bpsTotal`, set at create or replaced
with `POST /api/volumes/:id/io-limits`. There are no read/write splits or burst settings.

- The endpoint is a **full replacement**: an omitted field clears that ceiling, and an empty body
  removes both. Zero gets `400`.
- A QEMU agent advertises `supportsVolumeIOLimits`. Creating, attaching, or adding a ceiling is
  refused if it would target an agent without it. Firecracker does not offer it.
- The agent writes `<iotune>` into the domain at cold boot and hot attach. A later change uses
  `virDomainSetBlockIoTune` with the live and config flags, so it applies without a reboot and
  survives one.
- The agent reads the values back with `virDomainGetBlockIoTune` and reports only that readback as
  `ObservedVolumeState.ioLimits`. The VM manifest stores the desired limits, so they survive an
  agent restart and adoption.
- A report without limits means "this agent reports none", not "the ceilings were removed". An
  uncapped disk is reported as a present, empty value. The control plane does not advance a capped
  volume's observed generation without a current echo, so `conditions.converged` never rests on
  desired state alone.

To check enforcement end to end, run `fio` against the attached volume for at least 60 seconds
after a 10-second ramp (`direct=1`, one job, a working set larger than guest memory). Test IOPS
and bandwidth separately. The steady-state total must not exceed the ceiling by more than 10%.
Repeat after raising and lowering each limit while the VM runs, then after an agent restart and a
VM reboot.

### Placement

`VolumeService.selectAndReserveVolumeAgent` places a `local` volume on an online, QEMU-capable
agent that [serves the volume's project](./scheduler.md#who-an-agent-serves) and whose committed disk availability can hold the requested virtual size, and reserves that
capacity atomically in the coordination store.

- Create selects and reserves an agent before it accepts, and commits the replica row in the same
  transaction as the volume. If eligible hosts exist but none has room, create returns `409`.
- If no eligible agent exists at all, create is accepted and the volume then degrades with that
  reason.
- Agents report two disk figures. `availableDisk` is provisioned availability (total minus
  committed) and is what placement uses. `physicalFreeDisk` is the filesystem's free bytes, for
  utilization. Local volume virtual sizes and the worst-case size of local snapshot copies are
  committed, at a 1:1 allocation ratio. Ceph volumes are not charged to an agent's filesystem.

## Snapshots, restore, and export

### Snapshots

A volume snapshot is its own resource with a generation, an agent, and a finalizer; see
[Snapshots and checkpoints as desired artifacts](#snapshots-and-checkpoints-as-desired-artifacts).

| | `local` pool | `ceph` pool |
| --- | --- | --- |
| Mechanism | Independent, flattened qcow2 copy (`qemu-img convert -O qcow2`) at `<volumeId>/snapshots/<snapshotId>.qcow2` | `rbd snap create` |
| Cost | Reads and writes the volume's allocated data; refused up front when it does not fit | Constant time |
| Attached volume | Refused with `409` | Allowed, also while the guest runs |
| Clone | `qemu-img convert` of the file. An attached source's VM must be shut down, and the agent holds that VM's lane for the copy | Copy-on-write `rbd clone` on agents that offer `storage/ceph-live-clone-v1`; otherwise the source's VM must be shut down |

- **Local snapshots share nothing with the volume.** Writing the volume, deleting a sibling
  snapshot, or retrying a capture cannot change one. The source format is detected per volume.
- **Local snapshots need a detached volume** because a copy read while a guest writes is torn. The
  API refuses with `409` (`Volume.canSnapshot(in:)`), and the agent refuses a capture whose entry
  names an attached VM (`DesiredSnapshotCapture.attachedVMId`), since the volume may have been
  attached after the request.
- **A Ceph snapshot or clone of a volume in use is crash-consistent.** It holds what a disk would
  after a power loss; Strato does not freeze the guest's filesystems. A snapshot covers one volume,
  so two volumes of one VM are captured at different moments.
- **Ceph clones read unchanged blocks through their source.** A deleted source that still has
  clones is renamed to `strato-retired-<id>` and removed after its last clone. A clone with more
  than five ancestors is flattened into a full copy before it appears.

### Restoring a volume from a snapshot

`POST /api/volumes/:id/snapshots/:snapshotId/restore` replaces a volume's data with the
snapshot's, in both pool modes. It needs `volume:restore` on the volume. The snapshot and the
volume's other snapshots stay. What was written since the snapshot is lost unless another snapshot
holds it.

A restore is a counter, `restore_generation`, sent next to the snapshot's id
(`DesiredVolumeState.restore`). The agent stores the last count it applied beside the data
(`<volumeId>/.restored-generation` for a `local` volume, image metadata for an RBD image), restores
when the wanted count is higher, and reports the stored count. Only that report completes the
request.

- **The VM must be shut down.** The API answers `409` otherwise, and the agent holds the VM's lane
  for the whole restore. A start waits for it, and after a failed restore it waits until one
  succeeds, because the data may be a mix of old and restored.
- **The size stays.** A volume that grew since the snapshot keeps its size, with empty space at
  the end.
- **A snapshot that is being restored cannot be deleted,** and a volume cannot be restored while a
  snapshot or clone of it is being made.
- **A `local` restore writes a new file** and renames it over the volume. It needs free space for a
  second copy, and one that is cut short changes nothing. It is refused for a volume that holds
  [full-VM checkpoints](#full-vm-checkpoints), which live inside the replaced file.
- **A Ceph restore is `rbd snap rollback`,** which copies data and takes longer for a larger
  volume. One that is cut short is run again.
- **The agent must offer** `storage/volume-restore-v1`; the API refuses the request otherwise.

### Exporting a snapshot to object storage

`POST /api/volumes/:id/snapshots/:snapshotId/export` copies a snapshot to the control plane's
object store (`ImageObjectStore`), in both pool modes. It needs `volume:export` on the volume. The
snapshot's `exportedAt` is set when the copy is complete. `POST /api/volumes` with
`sourceSnapshotId` then makes a volume from it in any pool of the project, which needs
`volume:clone` on the snapshot's volume and neither the original host nor the original cluster.

- **Files.** The agent uploads the snapshot as files of about 256 MiB, each a complete
  `rbd diff v1` stream. Empty ranges are left out. `volume_snapshot_export_parts` records the size
  and SHA-256 that the control plane computed, and an agent checks both after a download.
- **Attempts.** Each try has its own ID, and the export counts only when a try is closed with all
  its files. The first file of a new try removes the files of the last one. Each file extends the
  deadline, so an export may take as long as it needs while it makes progress.
- **Limits on an agent.** The files of a try arrive in order, one at a time. Before the control
  plane stores one, it deletes those it replaces, and it allows in total the volume's size plus an
  eighth plus 16 MiB. A compromised agent therefore cannot fill the object store by starting over.
  A file that was stored but never recorded is deleted after 13 hours.
- **Incremental exports.** In a Ceph pool, an export holds the difference to the volume's newest
  earlier snapshot that has a complete export. Every fifteenth is a full one. An export that others
  build on outlives its snapshot (`snapshot_id` is then null), and so does one that a volume is
  still being made from. `VolumeSnapshotExportService.sweep` deletes it afterwards.
- **Quota.** An export reserves the volume's size when it is requested and is charged for its
  files once it is complete.
- **Lifetime.** Deleting the snapshot or its volume deletes the export. An export protects against
  losing a host or a cluster, not against a mistaken deletion.
- **The agent must offer** `storage/volume-snapshot-export-v1`, for the export and for a volume
  made from it.

A volume made from an export has `source_export_id` until an agent reports it present. Only an
agent that the volume is placed on may read the files, and only until then.

### Full-VM checkpoints

A volume snapshot is disk-only. A **checkpoint** captures guest RAM, device state, and disks at
one consistent point. The API is `POST/GET/DELETE /api/vms/:id/snapshots` plus `.../restore`, and
the table is `vm_snapshots`.

A checkpoint is a libvirt system checkpoint: one `domainSnapshotCreateXML` call whose document
(`DomainSnapshotXML`) names the tag and no disks, so libvirt captures every disk it can. The state
goes into an internal snapshot of the VM's own qcow2 disks, tagged `strato-<snapshotId>`. The agent
derives the tag from the ids on every call, so delete is idempotent, and a create whose reply was
lost is confirmed by asking libvirt whether the tag exists. Guest RAM is included only when the
domain is running.

- **Every writable disk must be qcow2.** That excludes every Ceph RBD volume and every writable
  raw volume. The API refuses such a checkpoint with `409` and names each blocking volume
  (`VMCheckpointEligibility`); read-only volumes do not count. The agent checks the live domain
  again before the capture and degrades the checkpoint at once with the same reason.
- **The UEFI variable store is included.** Libvirt refuses an internal snapshot of a pflash VM
  unless the varstore can hold one, so `DomainXMLBuilder` emits a qcow2 NVRAM varstore, and
  `LibvirtProbe.minimumVersion` requires libvirt 11.5 or newer for QEMU.
- **Checkpoints do not move between hosts.** Restore is pinned to the agent that took the
  checkpoint (`VMSnapshot.agentId`).
- **Restore** is `domainRevertToSnapshot` with the running flag. Reverting a shut-off domain
  starts it, so the VM only has to be defined on the agent. After an agent restart, the
  desired-state sync defines a stopped VM's domain again and the restore reverts that.
- **Delete** works on a stopped VM too.
- **Quota** counts only the machine state (`VMSnapshot.size`). The disks are already charged as
  volumes.
- **Concurrency.** A checkpoint has its own generation and attempt budget. It shares only the
  agent's per-VM serial lane with the VM's lifecycle, and guest metrics keep flowing during a
  capture.

### Snapshots and checkpoints as desired artifacts

Volume snapshots, full-VM checkpoints, and sandbox snapshots all run on the reconciliation loop.
"Checkpoint C exists for VM V" is a durable artifact with an identity, a footprint, and a host,
which an agent can list and converge on.

- **Capture and delete answer `202`** with `{resource, targetGeneration, mutationId}`. The client
  polls the artifact's `conditions`, where `converged` and a `degraded` that names the target
  generation are mutually exclusive. A delete succeeds when the artifact is absent, so the client
  polls the operations endpoint with `mutationId`, which also keeps a failure after `conditions`
  have dropped it.
- **The row outlives the delete.** It goes when the owning agent's full-list report omits the
  artifact. If the agent is offline, the delete clears the finalizer instead.
- **Captured metadata arrives on the observed report:** footprint, QEMU or Firecracker version,
  device nodes, fork layout, CPU template.
- **A capture never runs twice.** It is a create strategy that is read only while the artifact is
  absent from the host, so a repeated sync cannot pause a live guest again.
- **Statuses are observed.** `ObservedStateApplier` derives `creating`, `ready`, `available`, and
  `error` from what the agent reports; the control plane writes none of them itself.
- **Quota is checked again when the real footprint arrives.** Admission reserves an estimate (a
  checkpoint's memory grant, a sandbox's guest RAM), and the agent's report replaces it. If that
  puts an enabled quota over its limit, the artifact is deleted and its `errorMessage` names the
  quota. Volume snapshots are exempt; see [Volumes and the storage quota](#volumes-and-the-storage-quota).

The agent records what it captured in `SnapshotRecordStore`
(`<vm_storage_dir>/snapshot-records.json`). A Firecracker checkpoint's fork-layout version and CPU
template cannot be recovered from its files, and listing qcow2 internal snapshots would cost a
subprocess per VM per report. An artifact deleted outside Strato is reported as present until
something uses it; every backend's deletion is idempotent. If the record file cannot be read, the
agent reports `snapshots: nil`, never an empty list.

#### Retention

Every artifact has an optional absolute `expires_at`, set at creation from the request's
`ttlSeconds` or the fleet default.

| Setting | Effect |
| --- | --- |
| `SNAPSHOT_DEFAULT_TTL_SECONDS` | Fleet default. Unset by default: artifacts do not expire |
| `ttlSeconds` in the request | Overrides the default |
| `ttlSeconds: 0` | Keeps the artifact forever |

`SnapshotRetentionSweep` runs on one replica at a time and deletes expired artifacts the same way
an operator's `DELETE` does (quota release, audit trail, finalizer), as the `system` actor. It
refuses what a person would be refused, such as a sandbox snapshot that a fork depends on. There is
no count-based retention ("keep the last N").

## Quotas and capacity

### Volumes and the storage quota

Volumes, their snapshots, and their clones count against `ResourceQuota.maxStorage`, scoped by
project and environment. A volume's environment is resolved from the creating request (the
project's default when omitted), and a snapshot takes its volume's.

| Object | Admitted against | Charged |
| --- | --- | --- |
| Volume, clone | Requested `size`, and any larger materialized source size before attachment | Desired `size` |
| Resize | The increase | The new `size` |
| Volume snapshot | The parent volume's whole size | The parent volume's whole size |

- **A volume is charged its desired `size`,** not `observed_size_bytes`. Before a volume made from
  an image or a clone is attached, the control plane admits any amount by which the agent's
  materialized virtual size exceeds the request, and raises `size` to match. A blocked grow stays
  charged, because it lands without another API call.
- **A snapshot is charged its parent's size at capture,** the most it can occupy.
  `observed_size_bytes` shows its actual footprint for observability and billing and releases no
  quota. A snapshot is never deleted for exceeding a quota after capture.
- **A boot disk is a volume** and is counted once, in bytes and in volume count. `vms.disk` is the
  scheduler's host capacity request and is not part of the quota.
- **`max_volumes`** is an optional count limit. Unset means no limit.
- **Quota is released when the row is removed,** not at the `DELETE` request. `Volume.reap`
  recounts after the agent confirms the bytes are gone, which also covers the volume's snapshots.

The largest volume is 256 TiB (`Volume.maxSizeGB`).

### Ceph pools: quota is not capacity

The table above holds for Ceph pools too. RBD images are thin and clones store only their own
writes, so provisioned bytes overstate real use; they remain the quota basis because they are
predictable for a tenant. A Ceph snapshot keeps its parent-sized charge. An image base is charged
to nobody.

`CephCapacityAdmission` is a second, independent check on every new commitment in a Ceph pool:
data volume create, VM boot volume, clone, grow, and snapshot.

| Condition | Result |
| --- | --- |
| Observed raw usage (`CephCluster.capacityBytes`/`usedBytes`, from `ceph df`) at 85% or more | `409` |
| No observation, or one older than 15 minutes | Admitted without the check. Ceph still stops writes at its `full_ratio` |
| Project's pool is `preparing` in a cluster that Strato runs | Refused until the storage controller reports the project's identity |

The check compares a ratio and does not add the request's size, because a new thin image costs
nothing when it is created. In a cluster that Strato runs, the storage controller reports usage.
For a connected cluster, one agent of the site reads it every minute with the observer keyring
(`ExternalCephObserver`).

Quota and capacity are shown separately. Quota cards label storage as provisioned.
`GET /api/sites/{id}/ceph-cluster` carries a `capacity` assessment with observed bytes. A
project's storage-pool list says only whether each Ceph pool admits new storage, because the byte
counts describe a cluster shared with other projects.

## Pools and replicas

Every `Volume` belongs to a `StoragePool` with mode `local` or `ceph`.

| | `local` | `ceph` |
| --- | --- | --- |
| Backing | `filesystem` | RBD images in the project's pool and namespace |
| Eligible agents | `memberAgentIds`; an empty list allows any eligible agent | Agents of the pool's site with fresh Ceph-client health |
| Where data lives | One host. A `VolumeReplica` row records its agent, disk attachment, health, and generation | The cluster. The control plane records an execution owner; there are no host-local replica rows |
| Durability | The host's disk | The Ceph pool's replication, not a Strato setting |

The seeded `default` local pool is unrestricted. While a volume is attached,
`Volume.attachedAgentId` records the agent that runs the attachment.

`local` and `ceph` with these backings are the only supported configurations. A database upgrade
stops if a pool row has any other mode or backing; resolve such rows by hand.

## Object storage gateways

A site can have one S3 gateway (`object_storage_gateways`): a Ceph Object Gateway that an operator
[registered](../deployment/object-storage.md), or one that the site's own Ceph cluster
[runs](#gateways-that-strato-runs). Projects get accounts on it, which own their buckets.

One agent of the site manages the gateway, over HTTP alone, so it needs no Ceph software.
`ObjectStorageAuthority` picks it among those that offer `storage/object-storage-v5`.
Accounts, buckets, keys and VM roles continue to use v5 during rolling upgrades.
Only this agent's desired state carries the administrator's key. It looks at the gateway every minute, and
its report becomes the gateway's `health`, which is `unknown` once the last look is 15 minutes old.

The gateway can't tell an agent with old orders from one with new ones, so two must never work on
it at the same time:

- The choice is kept while the agent is online. Another one takes over only after the control plane
  has not heard from it for five minutes. An agent that is forced offline or removed gets no shorter
  time; `managed_until` keeps it for one whose row is gone.
- An agent stops working on the gateway four minutes after the last sync, or the last poll that
  brought nothing new. It checks this before each change.

### Gateways that Strato runs

A `managed` gateway is a part of the site's managed Ceph cluster, so its storage controller sets it
up (`CephClusterConfigurator+Gateway.swift`, ADR 0025). Projects' accounts and buckets on it are managed as on any other, by the agent that
`ObjectStorageAuthority` picks.

- **Desired state.** The cluster's plan has the gateway's ID and the generation of its settings, so a
  change raises the cluster's generation. `ManagedCephCluster.desired` adds the settings and the keys.
  If one of those can't be read, the whole cluster is left out of the message: a gateway that is
  missing from it is one to stop.
- **Services.** cephadm runs `rgw.strato` and `ingress.strato` (HAProxy and Keepalived) on the hosts
  with monitors. The agent keeps a digest of the settings it applied in the cluster's
  `strato/object-gateway` key, and applies them again when that or the hosts differ.
- **Start.** Nobody is told to manage the gateway before the storage controller has seen it running once
  (`deployed_at`). Running daemons aren't enough for that, as they may still have earlier settings: the
  controller also asks the gateway at its address, and looks at its certificate and name.
- **Pools.** `default.rgw.buckets.data` is made before the first gateway starts, because Ceph can't change
  how a pool keeps objects. No code path deletes the gateway's pools.
- **Lock order.** The cluster's row, the site's membership, then the gateway's row.

### Accounts

A project that reserves space at a site gets one RGW account there (`object_storage_accounts`), in
the Ceph tenant of its organization (`object_storage_tenants`). Strato generates the account's number
and the tenant's name, and neither ever changes.

- **Desired state.** Each account has a generation, which every change of its size and its deletion
  raise. The agent makes, resizes or deletes the account and reports the generation it reached. The
  control plane ignores a report about an earlier generation.
- **Drift.** An account that is as wanted is checked again every ten minutes.
- **Deletion.** The row stays until the agent reports the account gone. Only then is the quota
  released.
- **Foreign accounts.** The agent only touches an account whose name and tenant are the ones Strato
  gave it.
- **The right cluster.** The first report records the Ceph cluster's ID, and the agent makes no account
  before the control plane has sent that ID back. It leaves the gateway's accounts alone if the address
  ever leads to another cluster.
- **Quota.** `ResourceQuota` counts the reserved size, not what is stored, and only in quotas without
  an environment. The gateway enforces the size for each account. A size that shrank counts in full
  (`allowed_bytes`) until the agent reports the smaller one as done, and it can't go below what was last
  measured, because the gateway would keep what is stored.
- **Usage** is measured every five minutes for a whole account, from the statistics that the gateway
  keeps of its buckets, and the last 24 hours of its usage log. Reports repeat the last measurement with
  its time, so the control plane stores only newer ones.
- **A full cluster.** New buckets and larger reservations are refused by the same rule as new volumes
  (`CephCapacityAdmission`), if a known cluster has the ID that the gateway reported.
- **Lock order.** The projects' network locks, the gateway's row, the account's row, its buckets, then
  the quotas.

### Buckets

A bucket (`object_storage_buckets`) is a resource of its own in IAM, with the project as its parent.
It has a generation like an account, and its account's desired state carries it.

- **Strato's user.** Only somebody of the account can change its buckets. The agent makes a root user
  in each account, `strato-` and the end of the account's number, whose key the gateway makes and
  keeps. The agent asks for the key when it needs it, and it never reaches the control plane.
- **Drift.** The bucket's policy, versioning and lifecycle rules are checked with the bucket, every ten
  minutes. A lifecycle rule that has the wanted values is left alone, because setting it again makes the
  gateway start over with the bucket.
- **Public read** is a bucket policy that allows `s3:GetObject` to everyone. ACLs that would open more
  are always blocked. On private buckets, public policies are blocked too.
- **Deletion** goes through S3, which refuses it for a bucket with objects. The Admin Ops API could
  delete the objects too, even those that object lock protects, so the agent never uses it for that.
  A refused deletion is called off, so that a bucket doesn't vanish on the day it becomes empty.
- **Emptying** is a numbered request. The agent deletes page by page, for up to 20 seconds in each
  look, and reports the number once it is through. The control plane then stops sending it. An agent
  remembers what it has carried out, because by then there may be new objects. If it restarts before the
  control plane has heard, or another agent takes over, it goes through the bucket again. That is why
  `isEmptying` means that new objects may be deleted too, until it is false.

### Access keys

An access key (`object_storage_keys`) belongs to the account and names its buckets. Strato decides who
may hand one out, and the gateway enforces what it can do.

- **A user for each key.** The gateway knows a key as the user `key-<id>` of the account with one
  inline policy, which lists the actions and buckets and, if the key expires, the time. A user of an
  account may do nothing else.
- **The secret** is made by the control plane, stored encrypted and sent to the agent that manages the
  gateway, until it reports that the gateway has the key. After that nobody can read it from Strato. A
  key that the gateway lost can't be made again, which its `lastError` says.
- **Reused names.** A policy names buckets, not their IDs. When a bucket is gone, the keys lose it, and
  the agent makes no new bucket in the account until all its keys are as wanted. So an old key never
  opens a new bucket of the same name.
- **Revoking** deletes the user. The row stays until the gateway has done it. A deleted account's keys
  go before the account, which the gateway wouldn't delete otherwise.
- **Expiry** is enforced by the gateway's own clock. A sweep then revokes the key.
- **History.** Creation, revocation and expiry are audit events (`object_storage.key_*`), never with
  the secret.

### VMs without keys

A VM's access to buckets (`object_storage_roles`, with a row for each bucket in
`object_storage_role_buckets`) is a role in the account, `vm-<id>`. Its trust policy takes only
[identity tokens](./guest-identity.md#jwt-svids) of this VM that are meant for the audience
`strato-object-storage`. Its inline policy is made like that of a key.

- **Setting up.** The agent that manages the gateway makes the role, and makes the account trust
  Strato's issuer. The control plane tells the VM's host of the role only once the gateway has had it,
  and wakes the host at that moment.
- **Credentials.** The host gets a token for the VM from the control plane, and trades it for
  credentials with `AssumeRoleWithWebIdentity`. They are good for an hour, and the host renews them half an
  hour before they end. The metadata service hands them out at
  `/latest/meta-data/iam/security-credentials/`, behind its session token. The host keeps them only in
  memory. If it can't get them, it reports why (`bucket_credentials_problem`), which the API shows as the
  access's `issue`. A failed renewal counts only in the last 15 minutes of the old credentials.
- **The audience** is never given to the guest itself, and the control plane signs tokens for it only
  while the VM has a bucket. So `GUEST_IDENTITY_AUDIENCES` doesn't have to name it.
- **Taking away.** The role's policy decides at each request, so a change also applies to credentials
  that are already out. When the last bucket is taken away, the row stays without buckets until the
  gateway has deleted the role. A deleted VM's row goes at once, and the agent deletes every `vm-` role
  that it isn't told of.
- **Reused names** work as with keys: no new bucket before all roles are as wanted.
- **History.** `object_storage.vm_access_granted` and `object_storage.vm_access_revoked` in the audit
  log.

### Service account bucket roles

`service_bucket_roles` maps a service account and a project gateway account to
one `strato-sa-<uuid>` role. `service_bucket_grants` records its buckets. Both
role kinds share the 1,000-role limit under the gateway account lock.
`GET /api/service-accounts/{serviceAccountID}/buckets` lists sites. Append
`/{bucketId}` for PUT with `{"access":"read"}` or `{"access":"readWrite"}`, or
DELETE to revoke. Changes record `object_storage.service_account_granted` and
`object_storage.service_account_revoked`.

Service roles also require `storage/service-bucket-roles-v1` in both the
manager's offer and the agreement for its current inventory session. A
control plane sends `manages_service_roles` with the authoritative inventory,
including outstanding deletions. An older replica can omit the field even on a
new connection. Omission gives no authority to prune service roles. Only a
capable manager can confirm a service role generation.

The service account subjects section distinguishes a service role from a VM,
including when empty. Only the configured HTTPS SPIFFE issuer is eligible.
Each of up to 20 registered local identities gets an exact issuer, subject
and storage audience statement. Unsupported paths, foreign domains and
external API trusts provide no statements. Losing all eligible identities
removes the role. Changing issuer or domain requires removing grants and
granting them again. Gateway providers are shared and never pruned by ARN.

Changing an eligible SPIFFE registration rotates the affected role IDs and
cascades them to the grants in the same transaction. Removing a grant also rotates that site's
role. Reports must match the new ID, account and generation. A failed
cleanup blocks publishing a replacement. This does not rely on enforcement
of a session time cutoff. Verify prior sessions, immediate regrant, restart
and bucket name reuse on a disposable gateway before relying on revocation.

Before adding external issuers, verify scheme and claim handling, audience
arrays, certificate thumbprints and rotation against each supported gateway.
Every condition must hold on one statement. Never drop an unsupported
condition, use an API trust's audience, or disable TLS or JWKS checks.

## Subprocess budgets

Storage and provisioning commands run through `SubprocessRunner` with a `SubprocessBudget`: a
runtime ceiling and a ceiling on combined stdout and stderr.

| Command family | Runtime ceiling | Output ceiling |
| --- | --- | --- |
| `qemu-img` inspection and bench, hole punch, RBD inspection | 30 seconds | 1 MiB |
| `qemu-img` create and resize, RBD metadata, map, and unmap, `virsh` secret operations | 120 seconds | 1 MiB |
| UEFI varstore inspection and conversion | 30 seconds | 1 MiB |
| NoCloud ISO generation | 120 seconds | 1 MiB |
| Image conversion and import, ext4 population, update archive extraction | 300 seconds plus one second per MiB, at most 24 hours | 1 MiB |
| Remote RBD copy or flatten of unknown size | 1 hour | 1 MiB |
| Staged updater binary `--version` | 30 seconds | 64 KiB |

The per-MiB allowance uses the inspected virtual size for conversion, the planned filesystem size
for ext4, and the source file length for raw import and archive extraction. On a timeout the
runner sends SIGTERM, then SIGKILL after two seconds. An output overrun stops the command at once.

A timeout or output abort is a transient error, and it does not prove that every child process
has stopped using its files. Therefore:

- Disk and varstore retries use new staging paths and keep the aborted output and prepared inputs.
- An aborted updater keeps its workspace and cannot replace the live binary.
- Sandbox ext4 staging and RBD mutations write a building marker before they start. RBD markers
  are scoped to the image the command touches, and block further changes to it. Reading the image
  still works, so one marker doesn't hold up the host's other volumes.
- A Firecracker krbd map records a durable refusal before it runs, because an aborted map may have
  created a device without reporting its path. The refusal survives a restart and covers every
  access mode and credential for that image.

Nothing cleans these up by age. To recover, confirm that the process has stopped, and for a krbd
map inspect `rbd device list` and unmap or verify the exact cluster, pool, namespace, and image
device. Then remove the retained staging or marker.

The agent records its Firecracker krbd maps in `/var/lib/strato/ceph/krbd-mappings.json`. If that
file exists but can't be read, the agent keeps it and refuses Ceph disks on Firecracker until it can.
