# ADR 0021: Volume snapshots are exported as RBD diffs, through the control plane

- **Status**: Accepted
- **Date**: 2026-12-25
- **Scope**: STR-12, copies of volume snapshots outside their storage pool
- **Affects**: `volume_snapshot_exports`, snapshot and volume desired state, both storage backends, `ImageObjectStore`

## Context

A volume snapshot shares the fate of its storage: a `local` one dies with its
host, a Ceph one with its cluster. [ADR 0002](0002-ceph-for-distributed-block-storage.md)
planned copies in S3-compatible storage with `rbd export-diff` and
`rbd import-diff`, incremental after the first, from which a volume can be made
anywhere.

Sandbox snapshots already travel through the control plane, which owns the
object store (S3 or a directory). Agents have no credentials for it.

## Decision

### One format for both pool modes

An export is a list of files, each a complete stream in Ceph's `rbd diff v1`
format: records of data and of zeroes, with their offsets. An agent with a Ceph
pool lets `rbd` make and apply them. An agent with a `local` pool reads and
writes the same records itself. So a snapshot from one kind of pool can become a
volume in the other.

The files are about 256 MiB. A host needs that much free space instead of room
for the whole volume, and a broken transfer repeats one file.

### Through the control plane

Agents upload to and download from the control plane over mTLS, as they do for
sandbox snapshots. The control plane computes each file's SHA-256 while it
stores it, and an agent checks it after a download. Agents get no storage
credentials, and one check decides which agent may read what: only one that a
volume made from this export is placed on, until that volume exists.

The price is that all bytes pass through the control plane. Presigned S3 URLs
could avoid that later without changing the format.

### Desired state, not an operation

"This snapshot should also exist in object storage" is a field of the snapshot's
desired state. An agent uploads under an attempt ID of its own choice and closes
the attempt at the end. Until then the export doesn't exist for anyone. After a
crash, a new attempt replaces the old files.

### Bases are chosen by the control plane and kept while needed

An export in a Ceph pool holds only what changed since the volume's last
exported snapshot. After 14 exports that build on each other comes a whole one
again, so that a restore reads a bounded number of layers.

Deleting a snapshot whose export others build on keeps its files, and their
quota charge, until the last of those is gone.

- **Refusing the deletion** would make retention depend on hidden links between
  snapshots.
- **Merging the files** into the next export would rewrite large objects on every
  deletion.

If the base snapshot is gone from the pool, the agent writes a whole export.

## Consequences

- Losing a host or a cluster no longer loses the exported snapshots.
- Exports follow their snapshot: deleting it, or its volume, deletes the export
  too. They protect against lost storage, not against a mistaken deletion.
- A volume can only be made from an export of the same project.
- Exports are not encrypted by Strato. The bucket's own encryption applies.
- `local` pools always write whole exports, because their snapshots are
  independent files, and need free space for the snapshot's data while they do.
