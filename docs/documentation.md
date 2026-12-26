# Documentation map

Choose a path for the task you are doing. Existing page URLs remain the
canonical references; this map brings the guides and specialized procedures
together without moving them.

| Goal | Entry point |
| --- | --- |
| Understand the platform | [What is Strato?](./guide/what-is-strato.md) |
| Install and prepare a first VM | [Getting started](./guide/getting-started.md) |
| Use an existing installation | [User guide](./guide/user-guide.md) |
| Configure and operate Strato | [Deployment and operations](./deployment/overview.md) |
| Develop and validate changes | [Developer guide](./development/overview.md) |
| Integrate with the API | [API reference](./api-reference.md) |
| Understand subsystem design | [Architecture overview](./architecture/overview.md) |

## User tasks

[CLI installation and login](./guide/getting-started.md#install-the-cli),
[instance metadata](./guide/instance-metadata.md),
[graphics consoles](./guide/graphics-console.md), and
[Windows guests](./guide/windows-guests.md) cover workload access and provisioning.

## Operator tasks

The [deployment overview](./deployment/overview.md) indexes Compose, Kubernetes,
agent enrollment, IAM, health, rate limiting, logging, audit, Shared Signals,
and observability. Additional procedures:

| Procedure | Scope |
| --- | --- |
| [Ceph storage](./deployment/ceph.md) | Having Strato create and run a Ceph cluster on a site's hosts, and connecting an existing one |
| [Key service](./deployment/key-service.md) | Backing up, restoring and changing the service that signs VM and sandbox certificates |
| [Guest identity](./deployment/guest-identity.md) | Turning SPIFFE certificates on for VMs and sandboxes, finding problems, and responding to an incident |
| [Host memory profile](./deployment/host-memory-profile.md) | Explicit opt-in host policy and prerequisite validation |
| [QEMU block policy benchmark](./operations/qemu-block-policy-benchmark.md) | Acceptance matrix; does not claim measured benchmark results |

## Developer references

- [Local development](./development/local-development.md) and
  [E2E testing](./development/e2e-testing.md)
- [Code review](./development/code-review.md)
- [Kubernetes troubleshooting](./development/troubleshooting-k8s.md) and
  [WebAuthn debugging](./debugging/webauthn.md)
- [Mutation idempotency](./architecture/idempotency.md)
- [Architecture subsystem index](./architecture/overview.md#document-index)

## Implementation and validation status

This documentation follows repository `main`. Published images, releases, and
an installed deployment can be at different revisions. Read each page's status
and prerequisite notes before treating it as enabled behavior. Code present in
`main` does not by itself establish production acceptance.

- [Distributed storage](./architecture/distributed-storage.md) is a proposal
  with partial implementation; use [storage](./architecture/storage.md) for
  the current backend contract.
- [Guest identity](./deployment/guest-identity.md) is built, but a guest has not
  yet been given a certificate by a real control plane and key service.
- [Resource classes](./architecture/resource-classes-contract.md) and
  [burstable runtime](./architecture/burstable-runtime.md) describe
  burstable workloads: what they share, how hosts enforce it, and what to expect.
- [Sandbox suspension](./architecture/sandbox-suspension.md) records opt-in
  behavior and its pending real-VM acceptance.
- [Authorization edge audit](./architecture/authorization-edge-audit.md) is a
  point-in-time assessment, not a complete current security guarantee.

## Architecture decisions

| ADR | Decision |
| --- | --- |
| [0001](./adr/0001-declarative-agent-protocol.md) | Declarative agent protocol |
| [0002](./adr/0002-ceph-for-distributed-block-storage.md) | Ceph for distributed block storage |
| [0003](./adr/0003-imds-chassis-namespace.md) | IMDS chassis namespace |
| [0004](./adr/0004-cedar-for-authorization.md) | Cedar authorization |
| [0005](./adr/0005-agent-drives-libvirt-not-qemu.md) | Agent drives libvirt |
| [0006](./adr/0006-imds-session-auth.md) | IMDS session authentication |
| [0007](./adr/0007-coredns-per-chassis-namespace.md) | CoreDNS per chassis (superseded) |
| [0008](./adr/0008-resolver-in-host-namespace.md) | Resolver in the host namespace |
| [0009](./adr/0009-current-schema-baseline.md) | Current schema baseline |
| [0010](./adr/0010-layer-network-acls-with-ovn-tiers.md) | Layer network ACLs with OVN tiers |
| [0011](./adr/0011-keep-swift-tests-manual-in-pr-ci.md) | Keep Swift test runs manual in PR CI |
| [0012](./adr/0012-refuse-checkpoints-on-non-qcow2-disks.md) | Refuse checkpoints on non-qcow2 disks |
| [0013](./adr/0013-spiffe-for-the-valkey-hop.md) | SPIFFE for the control plane to Valkey (proposed) |
| [0014](./adr/0014-ceph-rgw-for-object-storage.md) | Ceph RGW for object storage |
| [0016](./adr/0016-outside-dns-served-from-exported-zones.md) | Outside DNS served from exported zones |
| [0017](./adr/0017-routed-site-uplinks.md) | One uplink layout per site, routed by the hosts |
| [0018](./adr/0018-key-service-for-guest-certificates.md) | A key service signs guest certificates |
| [0019](./adr/0019-share-snapshot-memory-through-one-file.md) | Sandboxes share snapshot memory through one file |
| [0020](./adr/0020-ceph-volumes-clone-one-image-base.md) | Ceph volumes are cloned from one stored copy of their image |
| [0021](./adr/0021-export-volume-snapshots-as-rbd-diffs.md) | Volume snapshots are exported as RBD diffs, through the control plane |
| [0022](./adr/0022-sandbox-previews-on-their-own-origin.md) | Sandbox previews have their own origin and always need sign-in |

Repository automation instructions under `docs/agents/` are intentionally
excluded from the published site. Contributors should read the root `AGENTS.md`
for those entry points.
