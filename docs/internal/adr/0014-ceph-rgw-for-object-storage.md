# ADR 0014: Ceph RGW for object storage

- **Status**: Accepted
- **Date**: 2026-12-23
- **Deciders**: Sam Schmitt
- **Scope**: S3-compatible buckets as a Strato service: backend, tenancy,
  permissions, credentials and quota
- **Builds on**: [ADR 0002](./0002-ceph-for-distributed-block-storage.md),
  which puts a Ceph cluster in each site for block volumes and leaves object
  storage as a product out of scope
- **Affects**: STR-414 and the "Object storage: S3 buckets on Ceph RGW" project

## Summary

Strato offers S3 buckets through the Ceph Object Gateway (RGW), one service per
`Site`. Strato owns buckets, access keys and permissions. RGW stores the
objects and enforces, on every request, the policies Strato has written to it.
A site can use an RGW someone else runs, or one that Strato runs on the site's
managed cluster ([ADR 0025](./0025-s3-gateways-on-managed-ceph-clusters.md)).

## Context

Strato already speaks S3 as a client (`S3ImageObjectStore`) but offers no
object storage to tenants. MinIO, the usual answer for self-hosted S3, was
archived on 2026-04-25 and is no longer maintained.

A tenant-facing service needs more than an S3 endpoint. It needs isolation
between projects, a quota per project, credentials narrower than "the whole
account", and a way for a VM to get credentials without a stored key.

### What was tested

A spike ran Ceph 20.2.6 with one monitor, one OSD and one RGW, driven over its
HTTP APIs.

- One account could not read another account's bucket (`403`).
- An account quota refused writes past the limit.
- Removing an IAM user's policy took effect on its next request.
- A 15-minute `AssumeRole` session limited to one prefix and to reads was held
  to both. Removing the role's policy stopped a session that was already open.
- `AssumeRoleWithWebIdentity` accepted a token whose `sub` was a VM SPIFFE ID
  and refused another VM's token, with tokens the spike signed itself.
- With one Ceph tenant per organization, two organizations each had a bucket
  called `assets`, and a second project in the same organization was refused
  the name. Signed requests, presigned URLs and bucket hostnames all reached
  the caller's own bucket. A caller from the other organization got `403`.
- Versioning, object lock, lifecycle rules, conditional writes and presigned
  URLs were accepted. No lifecycle rule was left to run.

The spike did not cover throughput, failure recovery, more than one gateway,
access from a real VM, or a token minted by Strato's SPIRE server.

## Decision

1. **RGW is the only object storage backend.** A site offers buckets when it
   has a Ceph cluster with an RGW, whether external or deployed by Strato.
   Other sites do not offer them.
2. **An external RGW comes first.** Registering an existing gateway on a site
   does not depend on Strato running Ceph (STR-157, STR-158). This follows ADR
   0002, where external clusters shipped before orchestration.
3. **Each project maps to one RGW account per site.** The account is the
   isolation boundary and carries the project's quota. RGW accounts arrived in
   Ceph 19.2, which is therefore the minimum version.
4. **Bucket names are unique within an organization.** All of an
   organization's accounts in a site share one Ceph tenant, which is RGW's
   namespace for bucket names. Two organizations can each have a bucket called
   `assets`; two projects in one organization cannot. The tenant name is an
   identifier fixed when the organization first uses object storage, never its
   display name, because it appears in public links and RGW policies. A bucket
   cannot change scheme later without changing its address.
5. **Cedar decides at grant time and RGW enforces at request time.** Strato
   renders a grant as an RGW IAM policy on a user or role, and removes the
   policy when the grant goes away. Strato is not on the S3 request path.
6. **Strato is the only way to create or delete a bucket.** Credentials that
   Strato issues never carry `s3:CreateBucket` or `s3:DeleteBucket`.
   Otherwise Strato and RGW would each hold a different list.
7. **An agent in the site applies changes to RGW.** Accounts, policies and
   quotas are desired state, and one designated agent reconciles them through
   RGW's admin and IAM APIs. This keeps ADR 0002's property that the control
   plane never needs to reach into a site.
8. **Object storage quota is reserved, not measured.** A project sets aside a
   size, which counts against its `ResourceQuota` in full and becomes its RGW
   account quota. This matches how volumes are charged (STR-163).
9. **VMs get temporary credentials from their own identity.** The agent
   exchanges a VM's JWT-SVID for S3 credentials through
   `AssumeRoleWithWebIdentity`, so no gateway-wide secret sits on a
   hypervisor. Static access keys remain for clients outside Strato.
10. **RGW's Swift API stays off.** On gateways Strato deploys, only S3, IAM,
    STS and the admin API are served.

## Consequences

### What this buys

- One storage system per site to run, monitor and upgrade, shared by volumes
  and buckets through separate pools.
- Accounts, quotas, IAM policies and STS come from RGW instead of being built
  in Strato.
- `ImageObjectStore`'s existing `s3` mode can use the same gateway.

### What this costs

- **Object storage inherits Ceph's floor.** Surviving a host failure takes
  about three nodes with real disks. Ceph on a single host works for
  development but has no redundancy across hosts.
- **Strato's SPIRE configuration has to change before decision 9 works.** RGW
  verifies bare keys only when they are RSA, and SPIRE signs with an elliptic
  curve key by default. RGW also needs an `iss` claim, which Strato does not
  configure, and an HTTPS endpoint that publishes the signing keys.
- **There are two policy languages.** Strato has to translate Cedar grants to
  RGW IAM policies. A grant whose conditions have no RGW equivalent must be
  refused, never widened.
- **Public links carry the organization.** An anonymous request has no
  organization of its own, so a public object is only reachable at
  `/<tenant>:<bucket>/<key>`. A plain path or a bucket hostname returns `404`.
  Signed requests and presigned URLs are not affected.
- **Policies must name the tenant.** RGW matched `arn:aws:s3::<tenant>:assets/*`
  and denied the usual `arn:aws:s3:::assets/*`, so a policy copied from AWS
  documentation grants nothing. Strato renders its own policies, always with
  the tenant.
- **A project with buckets cannot move to another organization.** Its account
  and buckets belong to the old organization's tenant. The transfer is refused
  until the buckets are gone, as it already is for projects with Ceph volume
  access.
- **A revoked grant is live until the agent has applied it.** If a site is
  disconnected from the control plane, its RGW keeps enforcing the last
  policies it was given.
- **Quota is approximate across several gateways.** Each RGW caches usage, so
  a project can briefly go past its limit.
- **VMs need a route to the gateway.** At first that means a network with
  external access. [ADR 0024](./0024-private-object-storage-through-the-host.md)
  adds a way for isolated networks.

## Alternatives considered

- **RustFS.** It is the closest replacement for MinIO, under Apache 2.0, with
  IAM, STS and quotas, and it needs no Ceph. Version 1.0 is from September
  2026, and the project published nine security advisories on 2026-12-21, one
  of them for bucket policies overriding explicit IAM denies. That is too
  unsettled for a tenant boundary. It is worth another look if running Ceph
  becomes the obstacle.
- **SeaweedFS.** It has broad S3, IAM and STS support under Apache 2.0. It
  published two critical authentication advisories on 2026-11-09, and lists
  self-healing as an enterprise feature.
- **Garage.** It is light and suits small or spread-out sites, but has no
  bucket versioning, bucket policies or object lock.
- **Versity S3 Gateway.** It serves S3 from an ordinary filesystem, so
  durability is whatever that filesystem provides.
- **Bucket names unique within a site.** With no Ceph tenant, public objects
  get ordinary S3 addresses and policies use ordinary ARNs. Rejected because
  one organization's names would block another's, and a "name is taken" error
  would reveal that another organization has that bucket.
- **A second, lighter backend for small sites.** Rejected because every
  permission, quota and credential feature would have to be built and tested
  twice.
- **Calling Cedar on each S3 request through RGW's OPA hook.** The hook works
  and fails closed, but its request body includes the user's S3 secret keys,
  and every S3 call would fail whenever Strato was unreachable.

These alternatives were compared from their documentation and security
advisories. Only RGW was run.

## Scope boundaries

Replication between sites, static website hosting, CephFS, and moving Strato's
own image storage onto RGW are not part of this decision.
