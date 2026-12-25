# ADR 0020: Ceph volumes are cloned from one stored copy of their image

- **Status**: Accepted
- **Date**: 2026-12-24
- **Scope**: STR-160, boot disks and image-sourced volumes in Ceph pools
- **Affects**: `ceph_image_bases`, the volume part of desired state, the agent's RBD backend, image deletion

## Context

[ADR 0002](0002-ceph-for-distributed-block-storage.md) chose Ceph for volumes
that any host in a site can open. The first version still downloaded and wrote
the whole image for every volume. RBD can clone a protected snapshot instead, in
the same time for any image size, and the clone stores only what it changes.

RBD refuses to unprotect a snapshot that has clones, or to remove its image.
STR-160 asks that deleting an image then either refuses with a clear reason or
flattens the clones, and that the choice is deliberate.

## Decision

### The copy is a volume that is never attached

Per storage pool and image artifact, the control plane keeps one image base. An
agent receives it in the list of volumes it already converges, with the image as
its source. Import, validation, retries, failure reports and confirmed deletion
are the ones volumes have. The only addition to the protocol is the field that
names the base in a volume's source.

A Strato storage pool is one project's namespace, and its cephx user reaches
nothing else. Projects therefore don't share a base, even for the same image:
sharing would need a namespace that every project can read.

### A missing base slows a create down but never fails it

Volumes wait for an import that is under way. When it fails, or no agent can do
it, they import the image themselves, as before.

### Deleting an image renames a base that is in use

Deletion neither refuses nor flattens. The agent renames the base out of the way
and removes it after its last clone. OpenStack Cinder's RBD driver does the same
for a deleted volume with clones.

- **Refusing** would tie an image to every VM ever made from it. On `local`
  pools an image can be deleted at any time, and users would have to know which
  pool each VM uses.
- **Flattening** copies the image into every clone. Deleting an unused-looking
  4 GiB image with 100 VMs would write 400 GiB, on an action meant to free
  space, and could fill the cluster.

The cost is that a deleted image takes space until the last VM made from it is
gone. That is at most one copy for each pool.

## Consequences

- Creating many VMs from one image writes the image once.
- All clones read unchanged blocks from the same RADOS objects.
- Clones use clone format 1, so that their features stay `layering` and
  `exclusive-lock`. Format 2 adds the `operations` feature, which the agent's
  exact feature check, there for krbd, refuses.
- The set of renamed images exists only in the cluster. Every volume deletion in
  a namespace looks for renamed images without clones there and removes them.
- Volumes cloned from volumes follow the same rule (STR-12): a deleted source is
  renamed and goes with its last clone. A chain of clones is cut at five ancestors.
- Bases of rarely used images are kept until the image is deleted. Removing idle
  ones can be added later without a protocol change.
