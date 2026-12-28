# Reaching floating IPs from outside

How outside routers learn the way to a site's floating IPs: over BGP at a BGP
site, or with static routes anywhere else.

## At a BGP site

At a site of type BGP ([ADR 0017](../../docs/internal/adr/0017-routed-site-uplinks.md))
every host announces the addresses that live on it, and the agent writes FRR's
config. OVN writes the addresses to kernel table 4200 on the host they are on, and
FRR announces that table. See
[networking](../../docs/architecture/networking.md#what-each-host-of-a-routed-site-announces).

If you run FRR yourself (`manage = false` under `[frr]`):

- Add `redistribute table-direct 4200` to your own config.
- Each project with an
  [announced private network](../../docs/architecture/networking.md#announcing-private-subnets-at-a-bgp-site)
  has another table, from 10001 to 14000. Add a `redistribute table-direct` line
  for each of those, in both address families, and the subnets to your outbound
  filter. `ip route show table all` on the project's gateway host shows the
  number.

To see what a host announces:

```sh
ip route show table 4200
ip -6 route show table 4200
vtysh -c 'show bgp summary'
```

The agent does not start with an `[ovn_dynamic_routing]` section in its config.
Delete the section and any `OVN_DYNAMIC_ROUTING_` environment variables.

## With static routes

Floating IPs also work without BGP:

- **Site with a range of uplink addresses:** each project's router has its own
  address. Route a floating IP to the `uplinkAddress` of the network it is
  attached to.
- **Site without a range:** route the floating pool's CIDR to the agent's uplink
  IP (`[ovn_uplink] external_cidr`).
- **Pool carved from the uplink subnet itself:** no route is needed. The VM's
  host answers ARP for the floating address directly (distributed NAT).
