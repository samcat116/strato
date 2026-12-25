# Ceph Storage

A volume on a host's own disks ties its VM to that host. Volumes in a Ceph
cluster can be reached from every host of the site, which is what live migration
needs. A site gets its cluster in one of two ways:

- **Strato creates and runs one** on the site's hosts. This page is about that.
- **You connect one that you already run.** Under **Sites → Ceph Storage →
  Connect an Existing One**, enter its FSID, its monitors and an observer
  keyring. Strato's hosts are then only clients of it.

::: warning Under construction
Strato can create the cluster, let it in on the site's hosts, and show its
health. It doesn't add the other hosts or any disks to the cluster yet, so the
cluster can't hold volumes. The [design](/architecture/distributed-storage) says
what comes next.
:::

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
loopback address, as at a site with [only routed links](/deployment/agents#hosts-with-only-routed-links),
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
then get the cluster's public SSH key.

`GET /api/sites/{id}/ceph-cluster` shows how far it is under
`management.conditions`, and Ceph's own health checks under `status`. A cluster
without disks warns with `TOO_FEW_OSDS`.

If creating it fails, the reason is in `management.conditions.degraded`, and the
storage controller tries again every five minutes after removing what the failed
attempt left. Until the cluster exists you can also hand the job to another host.

## Who can do what

- **The admin keyring stays on the storage controller**, in
  `/etc/ceph/ceph.client.admin.keyring`, readable by root alone and not encrypted.
  Root on that host has full control of the cluster and all data in it. The
  keyring never reaches the control plane.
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
site shows this. Its agent can't be removed or moved to another site while it has
the job.

## Remove the cluster

Strato never destroys a cluster. **Forget Cluster**, or `DELETE
/api/sites/{id}/ceph-cluster?leaveRunning=true`, makes Strato stop looking after
it. Its daemons, its data and the orchestrator's SSH key stay on the hosts. To
remove them as well, run this on each host. **It deletes all data in the cluster:**

```bash
cephadm rm-cluster --fsid <FSID> --force --zap-osds
```

Then delete the lines from `# BEGIN strato-agent` to `# END strato-agent` in
`/root/.ssh/authorized_keys`, and `/var/lib/strato/ceph-cluster`.
