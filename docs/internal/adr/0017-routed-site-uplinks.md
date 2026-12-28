# ADR 0017: One uplink layout per site, routed by the hosts

- **Status**: Accepted
- **Date**: 2026-12-23
- **Deciders**: Sam Schmitt
- **Scope**: How a site's VMs reach the outside network and are reached from it,
  and what each hypervisor does for that
- **Builds on**: STR-425, which gives each project at a site its own uplink
  address
- **Affects**: STR-383 and STR-433 to STR-448

LAN, BGP, and peered sites and announced private subnets are built. The
[networking architecture](../../architecture/networking.md) page describes what
runs today and has the outages measured at a BGP site.

## Summary

Every site gets the same OVN layout: one shared uplink switch, and at least two
gateway hosts for each project. What sits behind the provider bridge depends on
the site. A LAN site has a network card there. A routed site has nothing there:
the host's kernel routes the traffic, and FRR announces the addresses that live
on that host. Routed sites work with an upstream BGP router or without one.

## Context

Traffic between hypervisors travels in Geneve tunnels, which need only IP
reachability, so it already works across a routed fabric. The problems are where
traffic enters and leaves a site:

- **Floating IPs work only on the network controller's host.** OVN translates a
  floating IP on the VM's own host, but only the network controller gets the
  provider bridge and its mapping.
- **One host carries all other outbound traffic.** The agent pins every
  project's gateway to the network controller's host, with no standby.
- **BGP can announce only the gateway host.** Dynamic routing is set on each
  project router, and OVN installs its routes only where that router's gateway
  is active. FRR never gets a session anyway (STR-383).
- **Every project router has its own external switch.** Gateway failover and
  per-host announcements would have to be repeated for each one.

Operators also differ in what they can offer. Some have a BGP router, some have
a router that takes only static routes, and some have a flat LAN.

## Decision

1. **One layout for every site.** A single uplink switch replaces the switches
   per project. Each project router joins it with its own uplink address, so a
   site needs an address range (STR-425) to use it.
2. **Every host has the uplink.** Each agent sets up the provider bridge, its
   mapping and `ovn-monitor-all`, not only the network controller.
3. **OVN fails gateways over.** Each project router has two or more gateway
   hosts in priority order, and different projects prefer different hosts.
4. **A site is one of three types.** The operator picks it, and a site stays a
   LAN site until they change it.

   | Type | Behind the provider bridge | How outside traffic finds an address |
   | --- | --- | --- |
   | LAN | The network card | OVN answers ARP and neighbor discovery, as today |
   | BGP | Nothing | Each host announces its own addresses to the upstream router |
   | Peered | Nothing | The router has static routes to one virtual address (VRRP), and the hosts exchange routes with each other |

5. **At routed sites, packets leave through the host's kernel.** That covers BGP
   and peered sites. Any card, bond, VLAN or tunnel the kernel can route over
   will do, and the host keeps its own connection. The exit path is a setting
   per host, with the kernel as its only value for now, so a path that stays
   inside OVS can be added for smart NICs and DPUs.
6. **At routed sites, one advertiser router per host decides what is
   announced.** It is an OVN router tied to the host. It has a port on the
   uplink switch, no address, and carries no traffic. Through it, OVN writes the
   addresses that live on that host to kernel table 4200, and FRR announces that
   table.
7. **FRR is part of the agent's deployment, and the agent writes its config.**
   Peering over links without addresses (BGP unnumbered) is the default with an
   upstream router, and peering by address is available. An operator who runs FRR
   themselves can turn this off.
8. **The site holds what hosts must agree on, and the agent's config holds the
   rest.** The site has its type, AS number, pools, gateway address and gateway
   hosts. The agent has its network card, loopback and upstream links.
9. **Hosts in different subnets with no BGP router between them are not
   supported at first.** That router cannot know where each address lives, so
   the hosts would need extra tunnels.
10. **The LAN fixes come first.** They repair floating IPs and add gateway
    failover at existing sites, and the routed types build on them.

## What the layout requires

These rules came out of lab tests with OVN 26.03.0 and FRR 10.5.1 on three
emulated hosts. Breaking one gives a network that mostly works.

| Rule | Without it |
| --- | --- |
| `dynamic_neigh_routers=true` on every project router on the uplink switch | OVN stores an entry for each pair of projects, so flows grow with the square of their number |
| `ovn-monitor-all=true` on every host | A host kept announcing a floating IP after its VM had moved away |
| The same MAC address on every provider bridge at a routed site | OVN stores one MAC per gateway address for the whole site, so traffic breaks on the other hosts |
| `/32` and `/128` uplink ports at a routed site | A project cannot reach another project's floating IP, because OVN looks for it on a LAN that does not exist |
| Explicit BGP timers on every neighbor | FRR before 10.6.0 keeps a dead neighbor's routes for up to 30 seconds after BFD notices |
| A host firewall rule for traffic from the provider bridge at a routed site | VMs can reach services on their own host and on other hosts |

The last rule must ship together with the first routed site type.

## Consequences

- A failed gateway host cost its projects about 3 seconds of outbound traffic in
  the lab, at all three site types. Floating IPs on other hosts kept working.
  OVN does not copy connection state between gateway hosts, so open connections
  that use a project's shared address are expected to break.
- Floating IP traffic goes straight to the VM's host, so that capacity grows
  with the number of hosts. Other outbound traffic from one project is limited to
  one host, and at a peered site all inbound traffic passes through the host that
  holds the virtual address.
- Traffic that enters or leaves a routed site through the kernel cannot be
  offloaded to a smart NIC.
- Such a host forwards VM traffic through its own routing and firewall. The agent
  has to set forwarding options and notice a firewall that drops forwarded
  packets, which Docker's default rules do.
- With unnumbered peering a host has no route until FRR runs, so FRR must start
  from a config on disk, before the agent has reached the control plane.
- Routed sites need OVN 26.03 or later.
- An existing site moves over one project at a time, after it has an address
  range.
- Replacing a failed network controller stays manual, and OVN's central databases
  still run on one host per site.

### Scaling

Measured with the real OVN 26.03.0 central service and host controller against
made-up sites, on 4 cores, once per size. The growth is more reliable than the
exact numbers. All rows use `dynamic_neigh_routers`.

| Hosts, projects, floating IPs | Advertiser routers | Announcement rows | Central time to add a floating IP | Southbound memory |
| --- | --- | --- | --- | --- |
| 50, 200, 1,000 | None | 0 | 0.3 s | 271 MB |
| 50, 200, 1,000 | One per host | 60,050 | 0.7 s | 526 MB |
| 200, 200, 1,000 | One per host | 240,200 | 1.8 s | 1.3 GB |
| 50, 1,000, 5,000 | None | 0 | 1.4 s | 1.2 GB |
| 50, 1,000, 5,000 | One per host | 300,050 | 4.8 s | 2.6 GB |

- Without `dynamic_neigh_routers`, 400 projects made 391,000 flows. With it, 1,000
  projects made 177,000.
- Advertiser routers cost one row per host for every floating IP and every
  project's uplink address. Around 100,000 rows, which is about 100 hosts with
  1,000 floating IPs, the agent should write table 4200 itself instead. FRR
  announced routes written by hand in the lab. An agent that follows VMs and
  gateways to write them is neither built nor tested.

## Alternatives considered

- **Neutron's OVN BGP design as it is.** It shares the provider network, the port
  without an address and FRR on each host with this one. It also forwards through
  an OVN router per host and splits BGP sessions from OVN traffic with OpenFlow
  rules, which needs every fabric card inside an OVS bridge. That allows hardware
  offload, but it is much more to build, and there is no offload hardware to test
  on yet.
- **Fix the current design with a redirect port**, as STR-383 first suggested. It
  would bring the BGP session up, but only the gateway host would announce
  anything.
- **One advertiser router for the whole site.** It would remove the growth with
  the number of hosts. OVN 26.03 installs routes only for router ports tied to a
  host, so it does not work.
- **`dynamic-routing-redistribute-local-only` on today's project routers.** It
  stops the gateway host from announcing addresses that live elsewhere, but no
  other host starts to announce them.
- **EVPN between hosts.** OVN already knows where each VM is, and Geneve carries
  metadata that VXLAN cannot. EVPN may be added later at a site's edge, for
  private subnets that overlap or projects that span sites (STR-8).
- **Leave FRR's config to the operator.** Every host would need one by hand, and
  the timers and outbound filter are easy to get wrong.
