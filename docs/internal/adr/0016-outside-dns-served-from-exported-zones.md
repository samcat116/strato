# ADR 0016: Outside DNS served from exported zones

- **Status**: Accepted
- **Date**: 2026-12-23
- **Deciders**: Sam Schmitt
- **Scope**: How clients outside the overlay resolve names in Strato's DNS
  zones, what addresses they are given, and who may publish a zone to them
- **Builds on**: [ADR 0008](./0008-resolver-in-host-namespace.md), whose
  resolver answers guests only
- **Affects**: STR-41 and its sub-issues STR-426 to STR-429, and STR-425

## Summary

A stock CoreDNS beside the control plane answers for the zones a system
administrator has turned on for outside clients. A small exporter process,
which is the control plane's own binary, keeps CoreDNS's zone files current. It
learns of changes from the control plane as they happen and does not poll the
database. Clients are given the VMs' private addresses.

Docker Compose and the Helm chart can both run it. It is off by default.

## Context

Strato answers DNS inside the overlay in two places: OVN's `DNS` table and a
CoreDNS on each hypervisor, bound to a link-local address per network. Neither
can be reached from anywhere else. An operator who wants to open
`web.acme.internal` from a laptop has to look the address up and type it.

Resolving a name is only useful if the address it gives can be reached.
Networks with external access route their private subnets, but a lab test found
that two projects sharing a host's uplink also share one router address, so
only one of them can be reached. That is a routing defect of its own, STR-425.

## Decision

1. **Outside clients get private addresses.** They are the same answers a guest
   gets. The operator routes the private subnets to Strato, and STR-425 makes
   that work for more than one project.
2. **CoreDNS serves exported files.** Strato writes ordinary zone files and an
   unmodified CoreDNS serves them. Strato does not implement a DNS server.
3. **The exporter is event driven.** It holds a request open against the control
   plane, which answers when a zone changes. This is how agents already learn
   of desired state. The exporter has no database access, and if the control
   plane is down CoreDNS keeps serving the last files.
4. **The exporter signs in with a deployment secret.** `DNS_EXPORT_TOKEN` is
   set on the control plane and the exporter, and opens the export endpoint and
   nothing else. Without it the endpoint does not exist.
5. **The control plane decides serials.** Each exported zone has a stored serial
   that goes up when its contents change, so secondaries and CoreDNS notice
   every change whichever replica rendered it. A restored backup lowers the
   stored serials, so an exporter that has already served higher ones asks for
   serials above those.
6. **A zone is private until a system administrator turns it on.** The setting
   is `inboundEnabled` on the zone, changed through
   `PUT /api/dns-zones/{id}/inbound` with the platform action
   `platform:manageInboundDNS`.
7. **A name has one owner outside.** Two projects may both have
   `corp.example.com`, but only one can be on. A zone also cannot be on beneath
   or above another project's zone that is on, because the more specific zone
   would take names from the other.
8. **A zone that is on cannot be renamed.** The administrator approved a name,
   and a rename would let someone who can edit the zone claim a different one.
9. **Record views apply.** A record in the `external` view is left out, because
   these clients are on the operator's own network and see the internal side.
10. **Nothing listens by default.** A deployment that turns this on must name
    the addresses to listen on and the client ranges to answer.

## Consequences

- A project's editors can still add records to a zone that is on. Turning a
  zone on trusts that project with every name under it.
- Turning a zone on does not make its VMs reachable. VMs on a network without
  external access resolve and cannot be connected to, so the API returns a
  warning with the zone.
- Operators have to point their own resolvers at Strato for these names.
  Resolvers that validate DNSSEC need an exemption for private names such as
  `.internal`, and some drop private addresses from answers unless told
  otherwise. [Resolving names from outside](../../deployment/outside-dns.md) covers
  both.
- Strato's private addressing becomes visible to the clients that are allowed
  to ask.

## Alternatives considered

- **Answer with floating IPs.** Clients could reach the VMs without routed
  private subnets, but every VM would need a floating IP, and a name would mean
  a different address inside and outside.
- **DNS only, without fixing routing.** Rejected because with several projects
  on one uplink, most names would lead to addresses that do not answer.
- **Let the hypervisors' resolvers answer outside clients.** They hold only the
  zones of the networks they host, and they would expose hypervisors to clients
  that have no reason to reach them.
- **An exporter that polls the database.** Simpler, but slower to notice a
  change, a constant load when nothing changes, and another holder of database
  credentials.
- **A service account for the exporter.** Service accounts sign in with a SPIFFE
  JWT-SVID, which a deployment may not have, and no role grants reading zones
  across every organization. Adding one would be a wider permission than the one
  endpoint the exporter needs.
- **Write to an external DNS provider.** That is publication of public names,
  which is phase 6 of the DNS roadmap and serves a different need.
- **Leave the setting to project administrators.** Outside clients share one
  namespace, so one project could take a name another organization uses.
