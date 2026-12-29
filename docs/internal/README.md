# Internal documentation

Repository-only material. Nothing under `docs/internal/` or `docs/agents/` is
built into the published site (`srcExclude` in `docs/.vitepress/config.mts`).
Published pages describe the system as it is; the reasoning, proposals and
point-in-time records live here.

| Directory | Contents |
| --- | --- |
| [`adr/`](./adr/) | Architecture decision records: why a contract exists |
| [`proposals/`](./proposals/) | Designs that are not fully built; the published architecture pages are authoritative for current behavior |
| [`audits/`](./audits/) | Point-in-time assessments; not maintained after the date in the file name |
| [`validation/`](./validation/) | Acceptance and benchmark runbooks for changes that still need evidence |
| [`str-issue-numbers.csv`](./str-issue-numbers.csv) | The GitHub issue behind each old `STR-` number |
| [`../agents/`](../agents/) | Guidance for coding agents, entered from the root `AGENTS.md` |

Published pages do not reference ADRs; they state the current behavior themselves.
Where a published page must point at other material here, it uses a full GitHub
URL, never a relative path. Run
`npm run docs:check` in `docs/` to verify links and anchors.

## Architecture decisions

Add a record when a change makes or reverses an architectural decision. Number
it sequentially, and mark a superseded record in its own status line instead of
deleting it.

| ADR | Decision |
| --- | --- |
| [0001](./adr/0001-declarative-agent-protocol.md) | A fully declarative agent protocol |
| [0002](./adr/0002-ceph-for-distributed-block-storage.md) | Ceph/RBD for distributed block storage |
| [0003](./adr/0003-imds-chassis-namespace.md) | One network namespace per network per chassis for IMDS |
| [0004](./adr/0004-cedar-for-authorization.md) | Cedar replaces SpiceDB for authorization |
| [0005](./adr/0005-agent-drives-libvirt-not-qemu.md) | The agent drives libvirt rather than QEMU directly |
| [0006](./adr/0006-imds-session-auth.md) | The instance metadata service is IMDSv2-only, in EC2's spelling |
| [0007](./adr/0007-coredns-per-chassis-namespace.md) | The per-network resolver is a CoreDNS in the chassis namespace (superseded by 0008) |
| [0008](./adr/0008-resolver-in-host-namespace.md) | The per-network resolver runs in the host namespace |
| [0009](./adr/0009-current-schema-baseline.md) | Fresh databases start from one current-schema baseline |
| [0010](./adr/0010-layer-network-acls-with-ovn-tiers.md) | Layer network ACLs and security groups with OVN tiers |
| [0011](./adr/0011-keep-swift-tests-manual-in-pr-ci.md) | Keep Swift test runs manual in PR CI |
| [0012](./adr/0012-refuse-checkpoints-on-non-qcow2-disks.md) | Refuse full-VM checkpoints on non-qcow2 disks until vmstate has its own home |
| [0013](./adr/0013-spiffe-for-the-valkey-hop.md) | Authenticate the control plane to Valkey with SPIFFE, through Envoy (proposed) |
| [0014](./adr/0014-ceph-rgw-for-object-storage.md) | Ceph RGW for object storage |
| [0015](./adr/0015-agents-migrate-vms-directly.md) | Agents move a running VM between themselves, and the control plane records who owns it |
| [0016](./adr/0016-outside-dns-served-from-exported-zones.md) | Outside DNS served from exported zones |
| [0017](./adr/0017-routed-site-uplinks.md) | One uplink layout per site, routed by the hosts |
| [0018](./adr/0018-key-service-for-guest-certificates.md) | A key service signs guest certificates |
| [0019](./adr/0019-share-snapshot-memory-through-one-file.md) | Sandboxes share snapshot memory by loading one file, not through a page server |
| [0020](./adr/0020-ceph-volumes-clone-one-image-base.md) | Ceph volumes are cloned from one stored copy of their image |
| [0021](./adr/0021-export-volume-snapshots-as-rbd-diffs.md) | Volume snapshots are exported as RBD diffs, through the control plane |
| [0022](./adr/0022-sandbox-previews-on-their-own-origin.md) | Sandbox previews have their own origin and always need sign-in |
| [0023](./adr/0023-host-software-catalog-and-ownership.md) | Host software has one catalog and explicit ownership |
| [0024](./adr/0024-private-object-storage-through-the-host.md) | Guests reach object storage through their host |
| [0025](./adr/0025-s3-gateways-on-managed-ceph-clusters.md) | S3 gateways on Ceph clusters that Strato runs |
