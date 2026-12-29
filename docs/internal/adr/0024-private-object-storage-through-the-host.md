# ADR 0024: Guests reach object storage through their host

- **Status**: Accepted
- **Date**: 2026-12-29
- **Scope**: #1683, how guests on networks without external access use a site's S3 gateway
- **Affects**: agent, control plane, the resolver's host ports ([ADR 0008](./0008-resolver-in-host-namespace.md))

## Context

[ADR 0014](./0014-ceph-rgw-for-object-storage.md) left guests to reach the gateway over their network's external
access. A network without it, which is where databases and their backups tend to be, had no object storage. Turning
external access on for that alone gives a guest the internet as well, and sends all of its object traffic through
the site's gateway host.

Four things limit how this can be done:

- S3 signatures cover the host name, and the gateway's certificate is for it. Guests have to keep using the
  endpoint's name.
- Networks may have overlapping subnets, so a gateway that sees guest addresses can't tell where to reply.
- An isolated network may have no router, and its router no uplink.
- The site network holds more than the gateway. A route to it must not open the rest.

## Decision

**Each host passes on the connections of its own guests, at the address of their network's resolver.** A network has
a switch for it, `privateObjectStorage`, which is off by default.

- The resolver answers the gateway's name, and every name below it for buckets in the host name, with the network's
  own resolver address. It answers other record types for these names with nothing, so clients don't try IPv6.
- The agent listens at that address and copies bytes between the guest and the gateway. It doesn't end TLS and holds
  no key or certificate, so signatures and certificates stay valid and the host sees nothing it didn't see before.
- An nftables rule leads the gateway's port to the agent's own, 18333. The agent can't listen on port 443 itself where
  another service has that port on all of the host's addresses. The host's firewall for resolver ports lets only
  connections in that came by this rule.
- The gateway sees the host's address. Replies need no route to a guest network.

The resolver's address already solves the hard parts. It differs for each network, it is on every host with a guest,
guests have a route to it without a router, and replies find their way back by policy routing.

The proxy runs in the agent, on a thread of its own. Guests decide how many connections there are, so they are capped
for the host, by the descriptors the agent may open, and one network gets at most half of them. Connections on which
nothing moves for ten minutes are closed. The packet limit of the resolver's ports leaves the gateway's port out.

## Consequences

- **An update or restart of the agent cuts open connections.** S3 clients try again by themselves. Running VMs and DNS
  aren't affected.
- **Without CoreDNS or nftables on a host, there is none.** Guests then get the gateway's public address, as before.
- **Security groups still apply.** A group that restricts outgoing traffic needs a rule for the gateway's port. There is
  no implicit allow as for DNS, because this leads to a service that others share.
- **The gateway's logs show hosts, not guests.** Who made a request follows from the access key or role.
- **The endpoint needs a DNS name.** One that is an IP address can't be answered for.
- **A guest that uses another DNS server gets the public address.**
- Bandwidth goes through a process on the guest's host instead of through the site's gateway host. It copies in user
  space, which costs some CPU there.

## Alternatives considered

- **An OVN load balancer on the network's router**, with the gateways as backends. It would keep the data in the
  kernel. It needs a router with an uplink and SNAT, which is what an isolated network doesn't have, and all traffic
  would pass the one host that has the router's gateway port. The health of the backends would need one more probe.
- **A second network card in the site network.** Guests could reach everything there.
- **A proxy that ends TLS** (nginx, HAProxy, Envoy). It would need the gateway's certificate and key on every host, and
  is one more daemon to install and look after. Copying bytes takes little code.
- **A kernel DNAT on the host, straight to the gateway.** It forwards guests' packets into the site network, which the
  resolver's ports are built to rule out, needs SNAT for overlapping subnets, and can't follow a gateway name that has
  several addresses.
