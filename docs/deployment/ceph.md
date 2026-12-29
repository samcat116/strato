# Ceph Storage

A volume on a host's own disks ties its VM to that host. Volumes in a Ceph
cluster can be reached from every host of the site, which is what live migration
needs. A site gets its cluster in one of two ways:

- **Strato creates and runs one** on the site's hosts. This page is about that.
- **You connect one that you already run.** Under **Sites → Ceph Storage →
  Connect an Existing One**, enter its FSID, its monitors and an observer
  keyring. Strato's hosts are then only clients of it. One of them looks at its
  health and usage every minute.

A cluster should have **three hosts with at least one spare disk each**. Every volume is
then kept three times, on different hosts, so one host can fail without anyone noticing.
With fewer hosts, a cluster can [keep a single copy](#start-with-one-host) at first.

[Storage architecture](../architecture/storage.md) describes how volumes, images, snapshots and
quotas work in a Ceph pool.

## Prepare the hosts

Every host that is to run a part of the cluster needs cephadm's requirements:
Podman or Docker, LVM2, Python 3, a time service, and an SSH server on port 22
that lets root in with a key. On Ubuntu 26.04, the installer adds them with
`--ceph-cluster`. It can be run again on a host that already has an agent, or
install the packages yourself:

```bash
apt-get install podman lvm2 chrony openssh-server
# cephadm recommends Docker, which isn't needed next to Podman.
apt-get install --no-install-recommends cephadm
```

The agent must run directly on the host, not in a container. It reports what is
missing as its `ceph_cluster` dependency, and **Create a Cluster** lists it for
each host.

Hosts reach each other at the address of their overlay tunnels (`ovn_encap_ip`
in the agent's configuration, or the address of the default route without it).
Allow these ports between the site's hosts, and nowhere else:

| Port | For |
| --- | --- |
| TCP 22 | The orchestrator, which logs in to every host as root |
| TCP 3300 | Monitors |
| TCP 6800-7568 | Managers and disks |

The address must belong to a network card. A host whose tunnels end at a
loopback address, as at a site with [only routed links](./agents.md#hosts-with-only-routed-links),
can't run a monitor yet.

## Create the cluster

Open **Sites → Ceph Storage → Create a Cluster**, or:

```bash
curl -X POST "$STRATO/api/sites/$SITE/ceph-cluster/managed" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d '{}'
```

One host becomes the **storage controller**. Strato prefers one that isn't the
site's network controller; `storageControllerAgentId` names another. It pulls
Ceph's container image, creates the cluster with one monitor and one manager, and
reports its FSID and monitor address. This takes a few minutes. The other hosts
then let the cluster's orchestrator in and join it. Every host of the site that is
ready does, also one that is added later.

With three hosts, the cluster gets three monitors and survives the loss of any one
host. With one or two it has a single monitor, and stops when that host does.

`GET /api/sites/{id}/ceph-cluster` shows how far it is under
`management.conditions`, and Ceph's own health checks under `status`. A cluster
without disks warns with `TOO_FEW_OSDS`.

If creating it fails, the reason is in `management.conditions.degraded`, and the
storage controller tries again every five minutes after removing what the failed
attempt left. Until the cluster exists you can also hand the job to another host.

### Start with one host

Under **Copies of everything** choose **One, without protection**, or send
`{"replicaCount": 1}`. One host with one disk is then enough. **A disk that breaks takes
the volumes of all projects with it**, not only those that were on it, because Ceph spreads
each volume over all disks. Back up what you can't lose.

Ceph can't replace what it has only once. So Strato doesn't give up a disk or a host that
is down in such a cluster, and Ceph can't be [upgraded](#upgrade-ceph) while there is only
one host.

Once three hosts have a disk with enough room, choose **Keep Three Copies** in the site's
Ceph Storage dialog, or:

```bash
curl -X PUT "$STRATO/api/sites/$SITE/ceph-cluster/replica-count" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d '{"replicaCount": 3}'
```

Ceph makes the copies one after the other, while the volumes stay in use. Until that is
done, a disk that breaks can still take the volumes with it, no working disk or host
can leave the cluster, and Ceph can't be upgraded. A cluster can't go back to one copy.

## Give it disks

Ceph takes only disks that you mark for it, under **Storage → Devices** or
with `PATCH /api/storage-devices/{id}` and `{"osdEligible": true}`. A disk must be
empty: no partitions, no file system, no LVM. **Ceph overwrites it.** Strato names
disks to Ceph by their serial numbers, so one that has none can't be used.

The site's Ceph Storage dialog lists each host's disks and whether Ceph uses them.
Once a disk holds data, it can't be unmarked, but it can be
[taken out](#replace-or-remove-a-disk).

Every disk's daemon uses about 4 GiB of the host's memory. Strato doesn't count that when
it places VMs, so leave room for it.

When three hosts have a disk, or one in a cluster with a single copy, Strato creates the
pool `strato`, which holds the volumes of all projects.

## Give projects access

Under **Project Access**, choose a project and press **Give Access**, or:

```bash
curl -X PUT "$STRATO/api/sites/$SITE/ceph-cluster/projects/$PROJECT/managed" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d '{}'
```

The project gets a storage pool, and new volumes can be put there about a minute
later, when `isReady` is true. Strato makes the project's Ceph identity itself. It can
reach the project's own namespace and nothing else.

Removing the access takes the identity out of the cluster. It is refused while the
project has volumes there.

::: info Ceph's health warnings about AES keys
Projects' keys are of the older kind, for AES-128, because the Ceph libraries in Ubuntu
26.04 can't read the newer one. Ceph 20.2.6 warns about that with
`AUTH_INSECURE_KEYS_ALLOWED`, `AUTH_INSECURE_KEYS_CREATABLE` and
`AUTH_INSECURE_CLIENT_KEY_TYPE`. Strato mutes these three, and no others. Ceph's own
daemons use the newer keys.
:::

## How full it is

The dialog shows the space on all disks, and how much more volumes can hold. That is
about a third of it with three copies. Quotas are separate: they count the
size that volumes were given and not what they use.

| How full | What happens |
| --- | --- |
| 85% of all disks, or of a single one | Strato refuses new volumes, snapshots and larger sizes in the cluster |
| 90% of a disk | Ceph moves no more data to that disk |
| 95% of a disk | Ceph takes no more writes at all. Every VM with a volume in the cluster stands still |

Add disks at the first of these. Data isn't spread evenly, so one disk gets there
before the others do.

## Replace or remove a disk

Open the menu next to the disk in the site's Ceph Storage dialog.

- **Replace Disk** is for a disk that gets a successor in the same host. Ceph keeps its
  number for the new one, so less data moves.
- **Remove Disk** is for one that doesn't.

**A disk that is down** is given up at once. Swap it, wait until the new one shows under
**Storage → Devices**, and mark it for Ceph there. Its row then says In use, and the
progress of the copying is at the top of the dialog. If a daemon is down but its disk
is fine, look at that first: on the host, `cephadm logs --name osd.<number>` says why.

**A disk that works** is emptied first. That can take hours, and the dialog shows how
many placement groups are left. **Keep Disk** calls it off. At the end Ceph erases the
disk. Strato refuses to start when the other disks have no room for the data. Every copy
needs a host of its own, so with three hosts that have one disk each, none of the
disks can be emptied. In that case swap the disk while its host is off, and replace it
once Ceph shows it as down.

A disk that is pulled or breaks makes its daemon crash, which Ceph warns about with
`RECENT_CRASH`. Strato ends that warning when the disk has been replaced or removed.
For any other crash it stays for two weeks. `ceph crash ls` in a `cephadm shell` on the
storage controller lists them.

A disk that was given up while it was down keeps its old contents. Strato shows it as
faulted and won't give it to Ceph again until it is erased, with
`wipefs --all` and `sgdisk --zap-all`, for example.

The same through the API:

```bash
curl -X DELETE "$STRATO/api/sites/$SITE/ceph-cluster/osds/3?replace=true" \
  -H "Authorization: Bearer $TOKEN"
```

## Take a host out

Before an agent can be removed or moved to another site, its host has to leave the
cluster. Choose **Take Host Out** in the host's menu. Ceph moves its data to the other
hosts, erases its disks in the cluster, and removes its own daemons. VMs on the host aren't
affected, and they keep access to their volumes. **Keep Host** calls it off.

At least three other hosts need disks with enough room, once there is a pool, and more if the
cluster [splits objects](./object-storage.md#how-objects-are-kept) over four or six. If the
host is the storage controller, [give that job to another one](#when-the-storage-controller-is-gone)
first.

When a host with a monitor joins or leaves, Ceph restarts the daemons of all disks, one
after the other. VMs can wait a few seconds for their volumes then, so choose a quiet time.

A host that was off for a while needs nothing. Ceph can take ten minutes to notice that it
is back, and warns until then.

**Give Up Lost Host** is for a host that is broken for good, and only offered while its
agent is offline. Ceph then makes new copies of its data from the others. Should the host
come back after all, run this there before it joins again. **It deletes the Ceph data on
that host:**

```bash
cephadm rm-cluster --fsid <FSID> --force --zap-osds
```

Its agent also removes the cluster's SSH key when it starts again, and can't change its
site before that. If you removed the agent from Strato, nothing does that: reinstall the
host, or delete the key from `/root/.ssh/authorized_keys`.

A host that was taken out stays out until you choose **Let It In Again**. Its disks then
have to be marked for Ceph anew.

To empty a whole site, set its status to `draining` first. Ceph gets no new hosts and
disks there while the site isn't `active`.

## Upgrade Ceph

Strato doesn't upgrade Ceph by itself. Read Ceph's release notes, because there is no
way back to an older version, then enter the new image under **Upgrade Ceph**, such as
`quay.io/ceph/ceph:v20.2.7`. Ceph's orchestrator pulls it on every host and restarts one
daemon after another, while volumes stay usable. The cluster needs two hosts for it.

An upgrade stops at the first daemon that fails, and the dialog says why. **Try Again**
makes it go on. If a host was away, wait until its agent is online again. **Stop Upgrade**
leaves the cluster with two versions, which works, but isn't meant to last.

The hosts' own Ceph libraries, which VMs use, come from the operating system and are
upgraded with it. Upgrade the cluster before them.

## Who can do what

- **The admin keyring is on the storage controller and the other hosts with a
  monitor**, in `/etc/ceph/ceph.client.admin.keyring`, readable by root alone and not
  encrypted. Root on those hosts has full control of the cluster and all data in it.
  The keyring never reaches the control plane.
- **cephadm's own logs contain keys** too, `/var/log/ceph/cephadm.log` even the
  admin's. Only root and Ceph can read that directory. Don't send it to a log collector.
- **The cluster can log in to every host as root.** Ceph's orchestrator works
  over SSH. Its private key is in the cluster's own key store, which root on any
  monitor host can read. Strato writes the public key to
  `/root/.ssh/authorized_keys`, between two marker lines, and changes nothing else
  in that file.
- **The control plane can't log in anywhere.** It only passes the public key on.
- Traffic between the cluster's daemons and its clients is encrypted
  (messenger v2 in secure mode), and the older protocol is off.

Treat the hosts of one site as one trust domain: whoever has root on one that
runs a monitor can get root on the others.

## When the storage controller is gone

The cluster goes on without it, but nothing can change it until it is back. The
site shows this. **Move the storage controller** gives the job to another host with a
monitor, or `PUT /api/sites/{id}/ceph-cluster/storage-controller` does. The agent that
has the job can't be removed or moved to another site. On a cluster that has or had an S3 gateway,
the other host's agent must be new enough to run one.

## Remove the cluster

Remove the projects' access first. Strato never destroys a cluster. **Forget Cluster**, or `DELETE
/api/sites/{id}/ceph-cluster?leaveRunning=true`, makes Strato stop looking after
it. Its daemons, its data and the orchestrator's SSH key stay on the hosts, and Ceph keeps
its list of disks (`ceph orch ls osd`). To remove them as well, run this on each host.
**It deletes all data in the cluster:**

```bash
cephadm rm-cluster --fsid <FSID> --force --zap-osds
```

Then delete the lines from `# BEGIN strato-agent` to `# END strato-agent` in
`/root/.ssh/authorized_keys`, and `/var/lib/strato/ceph-cluster`.
