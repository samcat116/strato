# Distributed Storage

> **Status: partially implemented.** Phases 1 to 3 below, volumes in an existing
> Ceph cluster and live migration have shipped; [`storage.md`](../../architecture/storage.md)
> describes how they behave. Of phase 4, Strato can create a cluster (STR-157),
> add the site's hosts and disks to it, give projects access (STR-158), replace
> disks, take hosts out, and upgrade Ceph (STR-159). [Ceph Storage](../../deployment/ceph.md)
> is the operator's page.
>
> The choice of Ceph, and the reversal of the earlier ZFS + DRBD design, is
> recorded in [ADR 0002](../adr/0002-ceph-for-distributed-block-storage.md).
> Read that first for *why*; this document is *how*.

## Motivation

Volumes are files on one agent's local disk (`storage.md`, "Volume placement
across agents"). Three things are blocked by that:

- **Live migration.** A VM cannot move to another agent because its disk is
  not reachable from anywhere else. The `supportsLiveMigration` capability
  flag exists (`shared/Sources/StratoShared/HypervisorTypes.swift`) with no
  implementation behind it.
- **Durable snapshots.** Snapshots are local qcow2 copies stored beside the
  volume; losing the agent loses the volume and every snapshot with it.
- **Stateful workloads on managed Kubernetes** (#626), where an agent-pinned
  PVC pins the pod to the agent for the life of the volume.

The fix is to make a volume reachable from every agent in its site. We do
that with Ceph: RBD images in a per-site cluster, placed by CRUSH rather
than by us.

## Shape: one cluster per site

```
Site "us-east-1a"
├── agent-1   storage controller   mon + mgr + osd × 4   ceph client
├── agent-2   cluster member       mon       + osd × 4   ceph client
├── agent-3   cluster member       mon       + osd × 4   ceph client
└── agent-4   client only                                ceph client
                    │
                    └── RBD pool "strato" ── volumes as RBD images
```

A `Site` is already the group of agents sharing a routable underlay and one
OVN deployment — the same boundary a storage fault domain wants. Clusters do
not span sites; cross-site replication (RBD mirroring) is deliberately out
of scope.

Two roles are separable, and separating them is what makes this shippable in
pieces:

- **Ceph client** — has `ceph.conf` and a keyring, runs no daemons, and can
  open RBD images. Every agent that hosts workloads on a Ceph pool needs
  this and nothing more.
- **Cluster member** — additionally runs mon/mgr/OSD daemons under cephadm.

An agent can be a client of a cluster it is not a member of, which is
exactly the bring-your-own-Ceph case: a site whose pool points at an
existing external cluster has clients and no members. The same client code
path serves both.

**Exactly one member per site is the storage controller**, holding the admin
keyring and the cephadm SSH key. This mirrors the existing per-site network
controller (`SiteNetworkAuthority`) — including its problems, which that
file has already solved once: auto-designating the first eligible member,
reporting a controller-less site as a loud API error instead of a silent
stall (#743), and handling a *standing* designation whose agent has since
gone away (#833). The storage designation should reuse that shape rather
than reinvent it.

## Data model (control plane)

Phase 1 already split the logical volume from its physical home. Ceph
extends that model rather than replacing it.

```
StoragePool  (modified)
  mode: { local, ceph }               // `replicated` REMOVED (see below)
  backing: { filesystem }             // `zfs` REMOVED (see below)
  memberAgentIds: [String]            // local pools only; ceph uses siteId
  siteId: UUID?                       // NEW — ceph pools are site-scoped
  cephClusterId: UUID?                // NEW
  cephPoolName: String?               // NEW — the RBD pool within the cluster
  cephNamespace: String?              // NEW — per-project RBD namespace

CephCluster  (NEW)
  id, siteId
  fsid: String
  managed: Bool                       // orchestrated by us, or external
  monEndpoints: [String]
  clientName: String                  // cephx identity, e.g. client.strato
  keyringSecretRef: String            // never the key itself
  storageControllerAgentId: UUID?
  health: { unknown, ok, warning, error }  // last observed
  capacityBytes, usedBytes, observedAt, statusDetails
  // managed clusters only
  containerImage, clusterNetwork, orchestratorKey, bootstrappedAt
  plan                                // hosts, monitors, disks, projects as asked for
  contents                            // OSDs, pool and project identities as observed
  generation, observedGeneration, convergencePhase, lastError, …

CephClusterHost  (NEW — what each agent reports about its part)
  clusterId, agentId
  hostname, address, network, orchestratorKey, lastError, observedAt
  isEnrolled, orchestratorIssue       // what the storage controller says about it

StorageDevice  (NEW — physical inventory, see "Device inventory")
  id, agentId
  devicePath, stablePath, sizeBytes, model, serial, rotational
  role:  { unassigned, osd, excluded }
  state: { available, inUse, draining, faulted }
  osdId: Int?
```

`VolumeReplica` **narrows to `local` pools**. A Ceph volume has no per-copy
placement for Strato to track — CRUSH owns that, and mirroring it into
Postgres would produce a second, always-stale copy of the cluster's own map.
Replica *health* for a Ceph pool is a cluster-level property (`CephCluster.health`),
not a per-volume one.

### What the phase-1 fields mean now

Three fields on `StoragePool` were shaped by the DRBD design and need
explicit dispositions, or phase-2 implementers will each guess differently:

- **`mode: replicated` and `backing: zfs` are removed.** Neither had an
  executable backend. The current PostgreSQL baseline stores both as text
  with CHECK constraints, despite the model's Fluent `@Enum` wrappers.
  `RemoveReservedStoragePoolConfiguration` tightens those constraints and
  refuses unsupported stored values under a table lock before changing the
  schema. It never reinterprets an unsupported pool as local storage.
  `filesystem` remains the only backing value; Ceph does not use this field.
- **`replicationFactor` is removed.** Durability belongs to the external
  Ceph pool (`ceph osd pool get <pool> size`), not a second desired setting
  in Strato. Local pools continue to have one host-local copy per volume.
- **`memberAgentIds` stays, but does not gate Ceph pools.** For a `local`
  pool it is the eligibility list (empty = unrestricted). For a Ceph pool,
  `siteId` plus the Ceph-client capability decides, and `memberAgentIds` is
  not consulted.

### Naming and the attachment boundary

The volume's RBD identity follows the existing invariant that **the agent owns
naming**: the agent reports the pool and backend-owned image name it created
(for example, a namespace-qualified `vol-<uuid>`), and the control plane stores
and replays those fields verbatim. Delete still works from IDs alone.

Wire v51 completed the representation half of this boundary. The agent reports
a `DiskAttachment`, `VolumeReplica.diskAttachment` stores its JSON value, and
`VolumeSpec.attachment` replays it. An RBD image therefore keeps its pool,
image, cephx user, and monitor hosts as coordinates rather than placing a
`pool/image` string into a field whose other meaning is a host path.

Phase 2 still owns the placement half: a Ceph volume is site-reachable rather
than pinned to one replica agent, so admission and snapshot/clone routing must
use pool-aware reachability instead of inventing a synthetic host owner.

`StoragePool.agentCanReach` gains its third case: for `.ceph`, an agent
reaches the pool if it is a configured client of the pool's cluster —
membership in the site plus the Ceph-client capability. This is the entire
"placement" story for Ceph volumes.

## Data path (compute node)

```
guest ── virtio-blk ── QEMU ── librbd ──┐
                                        │  (network)
guest ── virtio-blk ── Firecracker ─────┤
                       /dev/rbdN (krbd) │
                                        ▼
                             Ceph OSDs across the site
```

- **QEMU** opens the image natively: `blockdev-add` with `driver=rbd`,
  carrying pool, image, cephx user and auth mode. No local file, no host
  path. This reuses the existing hot-plug path
  (`LibvirtService.attachDisk`/`detachDisk`, which sends libvirt a `<disk
  type='network'>` fragment) — it is a change to *what* is attached, not a new
  hypervisor driver.
- **Firecracker** has no librbd, so the agent maps the image with krbd
  (`rbd map` → `/dev/rbdN`) and hands Firecracker the resulting block
  device. The kernel RBD client lags librbd on features, and a `map` of an
  image using an unsupported one fails outright, so images that may be
  mapped must pin their feature set at create time rather than inheriting
  the cluster default. Concretely: enable `layering` and `exclusive-lock`
  (kernel ≥ 4.9); disable `object-map`, `fast-diff`, `deep-flatten`, and
  `journaling`, none of which krbd supports.
- **`exclusive-lock` matters for correctness**, not just features: it is
  what prevents two hosts from writing the same image, and its cooperative
  hand-off is what makes live migration safe. Enable it for QEMU images.

## `StorageBackend` and disk attachments as a sum type

The agent-side protocol (`agent/Sources/StratoAgentCore/StorageBackend.swift`)
survives largely intact — create, delete, resize, snapshot, clone, and info
all map onto `rbd` operations more directly than they map onto qemu-img. The
cross-backend boundary is `DiskAttachment`: it cannot be a host path plus
format because an RBD disk has no path.

`DiskAttachment` is now a typed value, exactly as NICs already did when
`NetworkAttachment` replaced an assumed TAP path:

```swift
enum DiskAttachment {
    case file(path: String, format: DiskFormat)      // today
    case blockDevice(path: String)                    // krbd, LVM later
    case rbd(pool: String, image: String, user: String, monHosts: [String])
}
```

Hypervisor drivers switch on it instead of opening a path. This shipped first
against the filesystem backend in wire v51, gated by the former JSON protocol's
exact registration handshake (it is now part of the protocol major 1 baseline),
while Ceph-client capability gating remains phase 2's host-readiness decision.

`CephRBDStorageBackend` then implements the protocol against `rbd`, and
registers in the agent's driver registry alongside `FileSystemStorageBackend`
the way hypervisor drivers do — one registration, no new switch sites.

## Deployment: cephadm under our reconciler

cephadm is itself declarative and level-triggered: `ceph orch apply -i <spec>`
states what should run where, and cephadm converges. That is the same
contract as our own reconciler, so the two nest cleanly:

```
control plane            desired state              storage controller
(what the fleet          ──────────────►            agent
 should look like)        DesiredStorageState        │
                                                     ├─ cephadm bootstrap (once)
                                                     ├─ ceph orch host add
                                                     ├─ ceph orch apply -i spec
                          ◄──────────────            └─ ceph -s / orch ls
                          ObservedStorageState
```

The control plane decides what should run where from its own model — which
agents are mons, which `StorageDevice` rows are OSDs — and never runs Ceph
commands itself. It sends that as typed fields rather than as finished Ceph
specs, so that an agent never applies text it can't check. The storage controller
renders and applies the specs. Nothing requires the control plane to reach into a
site.

### Bootstrap and host enrollment

1. An operator asks for a cluster. A site never gets one just because its hosts
   could run it. The control plane creates the `CephCluster` row, picks the FSID,
   designates a storage controller (`StorageControllerAuthority`) and tells it to
   bootstrap.
2. The agent runs `cephadm bootstrap` with that FSID on its tunnel address, which
   creates the first mon and mgr, writes `/etc/ceph/ceph.conf` and the admin
   keyring, and generates the orchestrator's SSH key pair.
3. The agent reports the mon endpoint, the public key and Ceph's health as
   observed state.
4. Every other member agent receives `ceph.pub` in its next desired-state
   sync and installs it into root's `authorized_keys`. This is the
   intra-site trust path ADR 0002 calls out: agents authorize each other,
   and the control plane distributes the key but never holds an SSH session.
5. The controller runs `ceph orch host add <host> <ip>` for each member that
   has confirmed key installation, then applies the monitor and OSD specs.

**Never two clusters, never lost data.** A bootstrap takes minutes, and the agent
can restart or the operator can pick another controller meanwhile. Three rules
keep that safe:

- `needs_bootstrap` is true only until the control plane has seen the cluster.
  After that no host creates one, whatever it finds on its disk.
- Choosing another controller before that gives the cluster a new FSID, so a late
  report from the first host can't be taken for the new one.
- The agent keeps a record of its attempt in
  `/var/lib/strato/ceph-cluster/bootstrap.json`. It removes a cluster only when
  the record says that it made that cluster and that the control plane never saw
  it. Disks are added only to a cluster that it has seen, so what is removed has
  never held data.

### What the cluster is made of

`CephClusterPlan` says which hosts belong to the cluster, which of them run
monitors, which disks are Ceph's, and which projects have an identity. The control
plane computes it again whenever a host reports, a disk is marked, or a project's
access changes. Only a different plan gives the cluster a new generation.

- **Hosts** join once root there accepts the orchestrator's key and the host lacks
  nothing. They stay when they are offline, because their daemons and data are
  still part of the cluster. Ceph knows hosts by name, so of two with the same name
  only the first joins, and the other one says why.
- **Monitors**: three once three hosts belong to the cluster, one before that. Two
  would be worse than one, because both would have to run. They stay where they are
  when more hosts join. The storage controller always has one. Every monitor host
  gets the admin keyring, so any of them can take over as storage controller. Its
  monitor's key would open the cluster anyway.
- **Disks**: one OSD spec for each host, with the `/dev/disk/by-id` paths of its
  marked disks. Only disks that are present are listed: a path that is missing makes
  Ceph skip the whole host. A path that disappears from a spec doesn't remove its
  OSD.
- **The pool** `strato` is created once three hosts have a disk, with three copies on
  different hosts. Fewer hosts couldn't take any writes. All projects share it, each
  in a namespace of its own.
- **A single copy** (`replicaCount` 1) is for a site that starts with one host, and is
  chosen when the cluster is created. The storage controller lowers Ceph's
  `osd_pool_default_size` before the first disk joins, because Ceph then makes its own
  pool `.mgr` with that many copies. It mutes `POOL_NO_REDUNDANCY`, and the site says the
  same as a notice. Strato refuses to write off a disk or host that is down, as nothing
  could replace its data. Two copies aren't offered, and there is no way back to one.
- **From one copy to three** the storage controller goes once three hosts have room, with
  `ceph osd pool set … size` for both pools. It sets 2 first, and 3 when every placement
  group is clean on two disks. `size 3` also raises `min_size` to 2, so a group with one
  copy would take no reads or writes until its second one is done. The generation has
  converged when all copies exist. Until then no working disk or host can leave and Ceph can't
  be upgraded, because any disk may hold the only copy of something. What is lost can
  still be given up. The storage controller does that once all data is available.
- **Projects**: the control plane makes each key, stores it encrypted, and sends it to
  the storage controller, which imports it. Volumes are refused until the storage
  controller reports the identity by name. That doesn't depend on the generation, so
  a disk that can't be prepared doesn't lock new projects out. An identity that is no
  longer wanted is removed from Ceph. Its namespace stays.

The storage controller compares the cluster with what is wanted after every change,
every 15 seconds while Ceph is still busy, and every 10 minutes otherwise. It looks
at health and usage every 30 seconds. What fails for one host doesn't hold up the
rest.

**Project keys are for AES-128.** Ceph 20.2.4 and 19.2.6 introduced `aes256k` keys
because the older kind can be tampered with (CVE-2025-30156), and new clusters accept
only those. The hosts' own librbd can't read them on Ubuntu 26.04 (20.2.0), so the
storage controller also allows `aes` once the first project gets access, and mutes the
three warnings that Ceph then shows. The daemons' keys and the tickets they accept
stay `aes256k`, which is what stops the forging of tickets that made the flaw serious.
When all hosts' libraries can read the newer keys, projects should get them.

Members must satisfy cephadm's host requirements — systemd, podman or
docker, LVM2, python3, working time sync — and let root in over SSH with a key.
The agent reports what is missing as the `ceph_cluster` dependency, so a site
cannot be configured for Ceph on hosts that cannot run it.

The agent runs `ceph` in a container of the cluster's own version (`cephadm
shell`) and not the host's copy. New clusters use `aes256k` keys, which clients
before 20.2.4 and 19.2.6 can't read, and Ubuntu 26.04 ships 20.2.0.

### Device inventory

Strato has no model of an agent's physical disks today, and Ceph needs one.
Agents report block devices (path, size, model, serial, rotational, whether
already in use); operators mark which are Ceph-eligible; the control plane
renders an OSD service spec from the marked set. Serial-keyed identity
matters — device paths are not stable across reboots, and an OSD spec that
follows `/dev/sdb` onto a different physical disk is a data-loss bug.

### Day two

What leaves the cluster is part of the plan like what is in it: `departures`
(hosts), `removals` (disks) and `upgrade`. The storage controller carries them out and
the control plane takes them off the plan once Ceph no longer knows the host or disk.
Until then all of it can be called off. An operator starts each of them. Strato never
removes anything because it looks broken.

- **A disk that works** goes with `ceph orch osd rm <id> --zap`, and `--replace` when it
  gets a successor. Its path leaves the OSD spec at the same moment, or cephadm would
  take the erased disk right back.
- **A disk whose OSD is down** can't go that way. The orchestrator waits for `ceph osd
  safe-to-destroy`, which is false until all copies are back, and with three hosts and
  three copies there is no place for them without this disk. So the storage controller
  uses `ceph osd destroy` (or `purge` without a successor), as soon as every placement
  group is available without the disk. A destroyed OSD keeps its number, which cephadm
  gives to the next disk of the same host. The `StorageDevice` row becomes `faulted` and
  stays so until its agent sees the disk empty.
- **Room.** Strato refuses to empty disks when the rest can't hold the data. That isn't a
  question of the sum: a host holds one copy of anything at most, so each of the
  remaining hosts counts with a third of the data or with 85% of its disks, whichever is
  less. A disk that is down needs no room, as its copies are missing anyway.
- **Hosts** go with `ceph orch host drain` and `host rm`. One that is lost goes with
  `host rm --offline --force`, only while its agent and Ceph both see it offline and all
  data is available without it. Its agent keeps the orchestrator's key until the host is
  out, and removes it then (`is_excluded`). An agent whose host is in the cluster can't
  be removed or change its site.
- **`Site.status`** other than `active` freezes growth: hosts and disks that are in the
  plan stay, and no others join.
- **Near-full.** New storage is refused from 85% on, of the whole cluster or of any one
  disk (`OSD_NEARFULL`, `OSD_BACKFILLFULL`, `OSD_FULL`). See `CephCapacityAdmission`.
- **Recovery.** `ceph status` says how many copies are missing or in the wrong place.
  The control plane passes that on. A change that moves data has no fixed time limit: its
  deadline moves for as long as the storage controller reports that it works on it.
- **Upgrades** are the operator's decision, and not part of the agents'
  [automatic updates](../../architecture/agent-updates.md). An agent can go back to its last
  version when an update fails, and Ceph can't. A new Ceph version can also need newer
  clients on the hosts. `ceph orch upgrade` does the staging, and needs a second manager to
  stand in. The image becomes the cluster's own once every daemon runs it. A host that goes
  away stops an upgrade, and Ceph may call it offline long after it is back. Trying again
  therefore changes to another manager first, which looks at the hosts anew.

## Security boundaries

Three of these are decisions that are cheap now and expensive later, so
they belong in the design rather than in an implementation's judgement.

**Tenant isolation: one namespace per project, decided up front.** The
naive shape — one RBD pool and one `client.strato` identity per site —
hands every client agent a key that reads and writes every volume in the
site, across projects and organizations. That is *worse* than today, where
a compromised agent reaches only the volumes it physically hosts. The
mitigation is RBD namespaces with per-project cephx users
(`profile rbd pool=<pool> namespace=<project>`), which is why
`StoragePool.cephNamespace` appears in the data model above. **An image's
namespace is fixed when it is created**, so retrofitting means migrating
every image — this cannot be a follow-up.

**Keyring storage.** `CephCluster.keyringSecretRef` is written above as a
reference rather than a key, but Strato has no secret-reference
indirection today (the nearest comparable secret, `OIDCProvider.clientSecret`,
is a plain column). Either build the indirection or store the key and say
so; a `…SecretRef` field name that dereferences to a plain column is worse
than an honest one.

**Wire encryption.** Volume I/O currently never leaves the host. After
this it crosses the site underlay, which SPIFFE does not cover — agent
mTLS secures the control channel, not RADOS traffic. Enable msgr2 `secure`
mode at bootstrap and separate the public network from the cluster
network; both are far cheaper to set at bootstrap than to retrofit onto a
cluster carrying data.

**Quota is not capacity.** `QuotaUsageAggregator` sums *provisioned* bytes
and `QuotaEnforcementService` admits creates against that total. RBD
clones consume only their own writes, so a project can sit at quota while
using nearly nothing; and near-full is a cluster-wide property spanning
every project in the site, so a site can refuse writes while every project
is under quota. Keep charging provisioned bytes — it is the predictable
number for tenants — but treat cluster capacity as a separate admission
check rather than assuming quota implies headroom. STR-163 built that check;
see [Ceph pools: quota is not capacity](../../architecture/storage.md#ceph-pools-quota-is-not-capacity).

## What the existing orchestration seams do now

**Scheduler: almost nothing.** The DRBD design needed
`selectAndReserveAgent` generalized to select N distinct agents with
anti-affinity. With Ceph that requirement disappears entirely — CRUSH places
data, and volume "placement" collapses to `agentCanReach`. The scheduler
keeps doing compute placement and gains only a "can this agent reach the
pool the VM's volumes live in" filter.

**Desired state: a storage channel alongside the VM one.** Mirroring
`DesiredVMState`, generation-guarded and level-triggered:

```swift
struct DesiredCephCluster {           // absent: no managed cluster here
    let clusterId: UUID
    let fsid: UUID
    let generation: Int64
    let orchestratorKey: String?      // SSH public key to authorize
    let controller: DesiredCephController?   // the storage controller only
}
struct DesiredCephController {
    let containerImage: String
    let clusterNetwork: String?
    let needsBootstrap: Bool
    let hosts: [DesiredCephHost]      // name, address, network, monitor, disks
    let pool: DesiredCephPool?
    let clients: [DesiredCephClient]  // name, namespace, key
}
```

Every agent of the site that has the protocol capability is a member. Whether an
agent is a client of a cluster stays with the volumes it is sent.

Note what this *does not* carry: per-volume region state. The DRBD design
needed `DesiredRegionState` per volume because Strato owned replica
placement. Here the desired state describes **daemon roles and cluster
shape** — a substantially smaller reconciler surface than the DRBD design
needed. Per-*volume* desired state is not this document's invention: it
arrives with the declarative volume migration
([ADR 0001](../adr/0001-declarative-agent-protocol.md), stage 5), and a
Ceph volume is simply a desired volume entry whose pool resolves to an RBD
image.

**Progress reporting: conditions, not an operations side-table.** Cluster
bootstrap, OSD provisioning, and backfill are slow, and the instinct is to
give them rows in an operations side-table. ADR 0001 deleted that table
(STR-152), so the correct home is the one every other resource uses:
`generation` / `observedGeneration` / `convergencePhase` / `lastError` on the
cluster resource, projected as a conditions block, with the
stuck-*convergence* sweep flipping `degraded` past budget.

ADR 0001's declarative volume conversion and the attachment sum type have now
both landed. Desired volume state owns lifecycle delivery; `DiskAttachment`
owns the realized storage reference. The remaining Ceph work builds on those
two boundaries rather than adding imperative `volume_*` RPCs back.

## Images on RBD

An image is written to a Ceph pool once, and every boot disk and
image-sourced volume there is a copy-on-write clone of it (STR-160,
[ADR 0020](../adr/0020-ceph-volumes-clone-one-image-base.md)). Create time no
longer depends on the image's size, and a clone stores only its own writes.
`ImageCacheService` still serves `local` pools, the one import into each Ceph
pool, and Firecracker artifacts that are not disk images (kernel, initramfs).

The stored copy is an **image base**: a row in `ceph_image_bases` for one
storage pool and one image artifact. A Strato pool belongs to one project in
one site, so a base in one site or project says nothing about another.

1. The first volume made from an artifact creates the row
   (`CephImageBaseService`). It is placed on an online agent of the site that
   reaches the pool and offers the `storage/ceph-image-base-v1` capability.
2. That agent sees the base as an ordinary volume with an image source that is
   never attached. It downloads the artifact through the same grant-scoped route
   as any other import and writes `strato-volume-<base id>`.
3. A volume's desired source names the base in `image_base_volume_id`. Its agent
   protects the base's `strato-base` snapshot and clones it. Until the base is
   there the volume waits, without using up an attempt. When the import
   finishes, the control plane sets `image_base_ready` and wakes the volume's
   agent. The flag exists to change the payload: without it, the agent's poll
   would answer `304` and the volume would wait for the next full fetch.

A base only makes creates faster, so nothing depends on having one. If its
import fails, or no online agent can do it, the control plane stops naming it
and each volume imports the image itself. The next new volume retries a failed
base. An agent without the capability ignores the field and imports.

**Deleting an image** never fails because of its clones and never copies data.
The base's row turns `absent` once its artifact is gone. If the base still has
clones, the agent renames it to `strato-retired-<base id>`, which librbd's
clones follow, and removes it after the last clone is deleted. Until then it
takes space in the pool although the image is gone. The row goes only when an
agent confirms the removal.

**Leaving a pool** (deleting a project's access, or pointing it at another pool
or namespace) first removes the bases, and answers `409` while an agent is at
it. If no agent has managed it after two minutes, for example because the
operator has already revoked the key, the images stay in the namespace and the
control plane logs their names.

Bases are charged to no quota and appear in no list. An unused base stays for as
long as its image does.

To test against a real cluster, set `STRATO_TEST_CEPH_LAB` to a directory with
`ceph.conf` and `p1.keyring`, whose user `client.p1` may use namespace `p1` of
the pool `strato`, and run `swift test --package-path agent --filter
CephRBDCluster`. The namespace must be empty.

Separately, and independently of the block work: Ceph RGW speaks S3, so it
can back `ImageObjectStore`'s existing `s3` mode with no code change. Offering
buckets to tenants through RGW is decided in
[ADR 0014](../adr/0014-ceph-rgw-for-object-storage.md) and not built yet.

## Snapshots and backup

An RBD snapshot freezes one moment of an image in constant time, also while a
guest writes it. The detached-only rule for snapshots (#747) and the
stopped-VM rule for clones therefore apply only to `local` pools (STR-12).

A copy of a volume in use is **crash-consistent**: it holds what a disk would
after a power loss. Journaling filesystems and databases recover from that, but
writes the guest had not flushed are missing. Strato does not freeze the guest's
filesystems first. A snapshot covers one volume, so two volumes of one VM are
frozen at two different moments.

- **Snapshot**: `rbd snap create`. Whoever holds the image's exclusive lock takes
  the snapshot between two writes, so it needs no help from the hypervisor
  driver.
- **Clone**: a protected snapshot `strato-clone-<target id>` of the source, and
  an `rbd clone` of it. Nothing is copied, so the time does not depend on the
  size, and the clone stores only its own writes. An agent says it does this with
  the `storage/ceph-live-clone-v1` capability. With an older agent, the API still
  asks for the source's VM to be shut down.

A clone reads unchanged blocks through its source. Deleting the source follows
the rule for images: it is renamed to `strato-retired-<id>` and removed after its
last clone. Deleting a clone removes the source's snapshot for it; a small object
`strato-clone-marker-<target id>` remembers which source that is. When a clone
goes, its marker is first renamed to `strato-released-marker-<target id>`. If the
agent stops before it has removed the source's snapshot, the next deletion in the
namespace finds that name and finishes. A clone with more than five
ancestors is flattened before it appears, because krbd follows at most 16 and
every ancestor takes space until its last clone is gone. Such a full copy needs
neither the source's snapshot nor the marker, so both are removed at once.

During an upgrade, an agent from before STR-12 can't delete a volume that has
clones. The deletion waits until the agent is upgraded or the clones are gone.

**Restore** puts a volume's data back to one of its snapshots, with
`rbd snap rollback`. Unlike a snapshot or a clone it copies data, so it takes
longer the larger the volume is, and the VM must be shut down. `local` pools
support it too; the rules that both share are in
[storage.md](../../architecture/storage.md#restoring-a-volume-from-a-snapshot). A rollback also
takes back the size that the volume had, so the agent grows it again afterwards.
A rollback that is cut short leaves a mix of old and restored data. The agent
does it again, and keeps the VM off until it has finished.

**Export** copies a snapshot to the control plane's object storage, with
`rbd export-diff`. After a volume's first export, only what changed since the
last exported snapshot is copied. A new volume in any pool, also in another
site or in a `local` pool, can be made from the copy. The rules that both pool
modes share are in
[storage.md](../../architecture/storage.md#exporting-a-snapshot-to-object-storage).

Full-VM **checkpoints** (`storage.md`, "Full-VM checkpoints") are a separate
mechanism and stay QEMU-internal for now. They are pinned to the agent that
took them because the machine state lives inside the VM's own qcow2 disks;
on RBD there is no qcow2 layer to hold an internal snapshot, and libvirt
refuses a full-system internal snapshot if any writable disk is not qcow2.
A checkpoint of a VM with a writable Ceph RBD volume is therefore **refused**
with a `409` that names the volume ([ADR 0012](../adr/0012-refuse-checkpoints-on-non-qcow2-disks.md),
STR-161). The intended fix is a separate vmstate object: an external
memory-only libvirt snapshot plus `rbd snap create` of each volume while the
guest is paused, with the memory image stored on RBD so the checkpoint is no
longer pinned to one agent. Until that lands, this is a real gap to close
before Ceph pools can be the default, not a detail.

## Live migration

With volumes reachable from any client in the site, moving a running VM is a
compute-side problem. [ADR 0015](../adr/0015-agents-migrate-vms-directly.md)
records the design; in short:

1. The scheduler picks a target agent in the site that reaches every pool the
   VM uses, can run the VM's [CPU type](../../guide/cpu-types.md) and has room.
2. The source agent connects to the target agent directly, over mTLS pinned to
   the identity the control plane named, and offers the VM.
3. QEMU on the target opens the *same* RBD images with the target's own Ceph
   credentials. The `exclusive-lock` hand-off, not a storage operation, is what
   moves write access. There is no detach/attach dance and no data movement.
4. QEMU streams memory and device state through the two agents while the guest
   keeps running, then pauses it for the last part.
5. The OVN logical switch port, and with it the VM's addresses and security
   groups, is offered to both chassis during the move and ends up on the target.
6. When the target reports the guest running, the control plane moves the VM and
   its volumes to it in one transaction and the source removes what is left.

The lock is not what prevents two running copies: it is handed over to whoever
asks. That guarantee comes from the migration record and the agents' journals.

## Phasing

Each phase is independently useful. The ordering principle is that the
**client path and the orchestration path are separable**, and the client
path is where all the value is.

1. **Disk attachments as a sum type (shipped in wire v51).** Replaced the
   path-carrying `DiskAttachment` and threaded it through hypervisor drivers,
   observed volume state, replica persistence, and VM specs. Pure refactor, no
   Ceph; the former exact-version registration handshake gated the wire change.
2. **Bring-your-own-Ceph client path.** `StoragePool.ceph` + `CephCluster`
   pointing at an existing cluster; `CephRBDStorageBackend`; QEMU `rbd`
   blockdev; agent advertises the Ceph-client capability; per-project RBD
   namespaces and pool-aware replica reachability/routing.
   **Volumes stop being agent-pinned here** — this alone unblocks #353 and
   #626.
3. **Device inventory.** `StorageDevice` reporting and operator marking.
   Prerequisite for anything orchestrated.
4. **Orchestrated cluster per site.** Storage-controller designation,
   cephadm bootstrap, key distribution, host add, mon/OSD service specs,
   health and capacity surfaced in the API and UI, plus the day-two
   operations above.
5. **RBD-native images and snapshots.** Base image + protected snapshot +
   COW clone boot disks; snapshots on attached volumes; restore; export to
   object storage. Done (STR-160, STR-12).
6. **Live migration** (#353), then the Kubernetes CSI driver (#626).

## Non-goals and cost

- **Cross-site replication** (RBD mirroring) is out of scope. It is the
  natural DR follow-up; decide it separately.
- **The `local` pool stays the default and stays supported.** Sites below
  roughly three nodes with real disks cannot run Ceph well, and that is a
  permanent product boundary rather than a gap to close. An operator who accepts
  the risk can still start with a single copy.
- **macOS agents stay local.** Firecracker is included via krbd; macOS is
  not.
- This is a quarters-not-weeks effort, and phase 4 hands us an ongoing
  operational surface (see ADR 0002, "What this costs"). Phases 1–2 deliver
  most of the user-visible value and none of that burden, which is why they
  come first.
