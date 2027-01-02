# Storage from the CLI

[Install the CLI and sign in](./getting-started.md#install-the-cli) before working with images, volumes and snapshots. These examples use shell variables for IDs. Set `PROJECT` to a project from `strato project list`. Project-scoped commands can use the current context's default project. For `volume list`, pass `--project` to narrow the results. Omitting it lists all visible projects.

## Prepare an image

Create an image from a local disk file, or ask the control plane to import one by URL.

```bash
strato image create linux --project "$PROJECT" --file ./linux.qcow2 --architecture x86_64
strato image create linux-arm --project "$PROJECT" --url "$IMAGE_URL" --checksum "$SHA256" --architecture arm64
strato image list --project "$PROJECT"
```

The control plane accepts files up to 4 GiB. A proxy can limit the whole request, including multipart headers. With the Compose proxy's 4 GiB request limit, keep the file below that limit to allow for those headers. Leave temporary disk space for one copy of the multipart upload and keep the source file unchanged during staging.

A URL import runs in the background. Set `IMAGE` to the returned image ID. Repeat `image status` until the image is `ready` before downloading it.

```bash
strato image status "$IMAGE" --project "$PROJECT"
strato image get "$IMAGE" --project "$PROJECT"
strato image update "$IMAGE" --project "$PROJECT" --default-cpu 2 --default-memory 2147483648
strato image download "$IMAGE" --project "$PROJECT" --file ./saved.qcow2
```

The default download kind is `disk-image`. Downloads require a new local path and publish the file only after success.

For a multi-artifact image, omit both `--url` and `--file` on create. Set `IMAGE` to the new image ID. Upload or fetch replaces any existing artifact of the same kind. Available kinds are `disk-image`, `kernel`, `initramfs` and `rootfs`.

```bash
strato image artifact upload "$IMAGE" kernel --project "$PROJECT" --file ./vmlinux
strato image artifact fetch "$IMAGE" rootfs --project "$PROJECT" --url "$ROOTFS_URL"
strato image status "$IMAGE" --project "$PROJECT"
```

The root filesystem fetch runs in the background. Repeat the status command until the image is `ready`. Even a completed kernel upload requires a ready image before download.

```bash
strato image download "$IMAGE" --project "$PROJECT" --kind kernel --file ./saved-kernel
```

To remove a single artifact, use `strato image artifact delete "$IMAGE" kernel --project "$PROJECT"`.

## Choose a storage pool

```bash
strato volume pools --project "$PROJECT"
```

Set `POOL` to a listed pool ID. Omitting `--pool` selects the deployment's local default. Live migration requires Ceph for all VM disks, including the managed boot volume. Set `NETWORK` to a network in the same project, then choose a Ceph pool for both VM and data volume creation.

For this QEMU example, set `IMAGE` back to the ready x86_64 disk image from the first example. The kernel and root filesystem pair alone supports Firecracker.

```bash
strato vm create web --image "$IMAGE" --network "$NETWORK" --project "$PROJECT" --pool "$POOL"
strato volume create data --project "$PROJECT" --pool "$POOL" --size 40 --format raw
strato volume list --project "$PROJECT"
```

Volume sizes are in GiB. Ceph requires raw disks. The VM lifecycle manages boot volumes. Standalone volumes are data volumes. To initialize one from an image, add `--source-image "$IMAGE"` to `volume create`.

## Manage a data volume

Set `VM` and `VOLUME` to the respective IDs. The QEMU VM and volume must share a project and environment. A VM's device names must be unique.

```bash
strato volume update "$VOLUME" --description "Web data"
strato volume attach "$VOLUME" --vm "$VM" --device-name disk1
strato volume get "$VOLUME"
strato volume resize "$VOLUME" --size 64
strato volume detach "$VOLUME"
strato volume clone "$VOLUME" --name data-copy
```

Resize takes the new total size. Check `volume get` for the observed size and convergence before growing the guest filesystem. Unmount the volume before detaching it.

On supported QEMU hosts, set combined read/write ceilings in operations and bytes per second. Each update replaces **both** limits. An omitted limit is cleared. Use `--clear` alone to remove both. Check the applied limits in `volume get` to verify enforcement on an attached volume.

```bash
strato volume set-io-limits "$VOLUME" --iops 500 --bps 104857600
strato volume set-io-limits "$VOLUME" --clear
```

## Capture, export and restore

Detach local volumes before capturing a snapshot. A Ceph volume can remain attached, but the snapshot may lack unflushed guest writes.

```bash
strato volume snapshot create "$VOLUME" --name before-upgrade
strato volume snapshot list "$VOLUME"
strato volume snapshot list --project "$PROJECT"
```

Set `SNAPSHOT` to the returned snapshot ID. Export to project storage before using the snapshot to create a separate volume in another pool.

```bash
strato volume snapshot export "$VOLUME" "$SNAPSHOT"
strato volume create recovered --project "$PROJECT" --pool "$POOL" --size 64 --source-snapshot "$SNAPSHOT"
```

**In-place restore discards later writes.** Shut down any attached VM first, then use `strato volume snapshot restore "$VOLUME" "$SNAPSHOT"`. A snapshot deletion with `strato volume snapshot delete "$VOLUME" "$SNAPSHOT"` also removes its exported copy.

VM checkpoints include memory, device state and disks. Capture requires a running or paused VM whose writable disks all use qcow2. This excludes writable Ceph disks.

```bash
strato vm snapshot create "$VM" --name before-upgrade --ttl 86400
strato vm snapshot list "$VM"
```

Set `CHECKPOINT` to the checkpoint ID. To rewind the VM and resume it with the captured state, use `strato vm snapshot restore "$VM" "$CHECKPOINT"`. Later writes are lost. To remove the checkpoint, use `strato vm snapshot delete "$VM" "$CHECKPOINT"`.

**A restore also rewinds the guest's clock.** Strato sets the clock to the current time right after the restore if the guest runs a guest agent: the Strato guest agent or QEMU's. Without one, the clock stays at the time of the checkpoint until the guest's own time synchronization corrects it, which can take half an hour. The VM's log then has a warning with the reason. In a network without a time server nothing corrects it, so give such VMs a guest agent before you take checkpoints. Strato installs QEMU's at the first boot only if the VM can reach its distribution's package server. The Strato guest agent (`strato vm create --guest-agent`) needs no internet access. Some distributions, such as Red Hat's, don't let QEMU's guest agent run commands. There it needs `hwclock` to set the clock, which they install by default.

Async mutations wait up to ten minutes by default. Use `--no-wait -o json` for an immediate receipt. For a large export or restore, follow the returned operation ID with `strato operation wait "$OPERATION" --timeout 3700`. A client timeout does not cancel the operation.
