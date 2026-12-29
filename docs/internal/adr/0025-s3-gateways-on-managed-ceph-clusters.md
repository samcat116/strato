# ADR 0025: S3 gateways on Ceph clusters that Strato runs

- **Status**: Accepted
- **Date**: 2026-12-29
- **Scope**: #1679, running a site's S3 gateway instead of registering one
- **Builds on**: [ADR 0002](./0002-ceph-for-distributed-block-storage.md) and
  [ADR 0014](./0014-ceph-rgw-for-object-storage.md)
- **Affects**: agent, control plane

## Context

Strato runs Ceph clusters through cephadm, and manages projects' accounts on a Ceph Object Gateway (RGW) that
somebody else set up. A site with a cluster of Strato's still needed an operator who sets up a gateway, its load
balancer, certificate, DNS name and administrator by hand.

## Decision

**The gateway is a part of the cluster.** The storage controller, which already gives cephadm its orders, applies
two more services to the hosts with monitors: `rgw` and, in front of it, `ingress`, which is HAProxy with
Keepalived. One address moves between the hosts.

- The settings are in `object_storage_gateways`, as for a registered gateway. The cluster's plan refers to them by
  generation, so they get to the storage controller in the same way as everything else.
- Everything after that is unchanged. The agent that `ObjectStorageAuthority` picks manages accounts, buckets and
  keys over HTTP at the gateway's endpoint, once the storage controller has seen it running.
- Strato makes up the administrator's key. The storage controller creates the user with it, with only the
  capabilities that a registered gateway needs.
- TLS ends at HAProxy, and is used again between it and the gateways. Swift is off.
- The operator brings the certificate, the address and the DNS record.

**Objects are copied, or split 2+2 or 4+2 over hosts, and this can't change later.** The pool is made with the
first gateway and stays when it is removed.

- 2+1 fits the usual three hosts, but Ceph then stops writes to some objects as soon as one host is away. It would
  be less available than the volumes beside it.
- Changing the layout means copying everything into another pool. Storage classes could do that later.

## What was tested

With Ceph 20.2.6 in a lab, with daemons started by hand:

- With two gateways, a policy, a key or a user that was removed on one was refused by the other within
  milliseconds, also for a public bucket. So several gateways don't delay revocation.
- With HAProxy configured from cephadm's own template, none of 40 requests failed when one gateway was killed.
- With `erasure-2-2` on four hosts, reads and writes went on without one of them.
- RGW uses a data pool that exists already, with whatever layout it has.

cephadm itself needs systemd and containers, so its part was checked only against its own parser of service
specs. Setting a gateway up on real hosts, and Keepalived moving the address, are still to be tested.

## Consequences

- HAProxy's and Keepalived's images come from quay.io, as chosen by the cluster's cephadm release.
- The hosts with monitors have to share a network segment. A site with only routed links can't have such a gateway.
- The address is on one host at a time, so all of a site's object traffic enters through that host.
- The gateway's private key and the administrator's key are on the storage controller and, for cephadm, in the
  cluster's configuration database. Whoever controls the storage controller could already read all data.
- Certificates aren't renewed by Strato. The API shows when they end.
- If Strato forgets the cluster, the gateway becomes a registered one and goes on.

## Alternatives considered

- **A gateway in a container that the agent starts.** It would need its own placement, health checks and upgrades,
  which cephadm has.
- **An OVN load balancer in front.** It serves tenant networks, and would tie the site's storage to the overlay.
- **A gateway on every host.** Three are enough for availability, and each takes memory from VMs. The number can
  become a setting when throughput asks for it.
- **Self-signed certificates.** Every S3 client would have to be told to trust them.
