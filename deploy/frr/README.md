# Reaching floating IPs from outside

## At a BGP site

At a site of type BGP ([ADR 0017](../../docs/adr/0017-routed-site-uplinks.md))
every host announces the addresses that live on it, and the agent writes FRR's
config. OVN writes the addresses to kernel table 4200 on the host they are on, and
FRR announces that table. If you run FRR yourself (`manage = false` under
`[frr]`), add `redistribute table-direct 4200` to your own config. See
[networking](../../docs/architecture/networking.md#what-each-host-of-a-routed-site-announces).

Each project with an
[announced private network](../../docs/architecture/networking.md#announcing-private-subnets-at-a-bgp-site)
has another table, from 42001 up. With your own config you also need a
`redistribute table-direct` line for each of those, in both address families, and
the subnets in your outbound filter. `ip route show table all` on the project's
gateway host shows the number.

To see what a host announces:

```sh
ip route show table 4200
ip -6 route show table 4200
vtysh -c 'show bgp summary'
```

The agent no longer has an `[ovn_dynamic_routing]` section and doesn't start with
one. Delete it, and any `OVN_DYNAMIC_ROUTING_` environment variables. A BGP
session in a VRF that you set up for it has nothing to announce anymore.

## With static routes

Floating IPs also work without BGP: point the floating pool's CIDR at the
agent's uplink IP (`[ovn_uplink] external_cidr`) on your upstream router. At a
site with a range of uplink addresses, each project's router has its own: route a
floating IP to the `uplinkAddress` of the network it is attached to. If the pool
is carved from the uplink subnet itself, no route is needed at all. The VM's host
answers ARP for the floating address directly (distributed NAT).
