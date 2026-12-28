# Reaching floating IPs from outside

How outside routers learn the way to a site's floating IPs: over BGP at a BGP
site, or with static routes anywhere else.

## At a BGP site

At a site of type BGP ([ADR 0017](../../docs/internal/adr/0017-routed-site-uplinks.md))
every host announces the addresses that live on it, and the agent writes FRR's
config. OVN writes the addresses to kernel table 4200 on the host they are on, and
FRR announces that table. See
[networking](../../docs/architecture/networking.md#what-each-host-of-a-routed-site-announces).

### Setting it up

You need a loopback address for each host, one AS number for all hosts, another
for the routers in front of them, a floating IP pool, and a range of uplink
addresses. The examples use loopbacks from `10.255.0.0/24` and `2001:db8:ff::/64`,
AS 64512 for the hosts and 65001 for the routers, and `203.0.113.0/24` for the
floating IPs and uplink addresses.

1. **Links.** Connect each host to the routers with one or more cables. Bring the
   links up at boot, with link-local IPv6 and without an address or DHCP. FRR does
   not bring a link up.
2. **Routers.** Set up BGP on every link to a host. This is a full config for a
   router that runs FRR, with two links to each of two hosts:

   ```
   ip prefix-list STRATO seq 5 permit 10.255.0.0/24 ge 32
   ip prefix-list STRATO seq 10 permit 203.0.113.0/24 ge 32
   ipv6 prefix-list STRATO seq 5 permit 2001:db8:ff::/64 ge 128
   ipv6 prefix-list STRATO seq 10 permit 2001:db8:cb::/64 ge 128
   !
   route-map STRATO4 permit 10
    match ip address prefix-list STRATO
   exit
   route-map STRATO6 permit 10
    match ipv6 address prefix-list STRATO
   exit
   !
   router bgp 65001
    no bgp default ipv4-unicast
    bgp bestpath as-path multipath-relax
    neighbor HOSTS peer-group
    neighbor HOSTS remote-as external
    neighbor HOSTS bfd
    neighbor HOSTS timers 3 9
    neighbor swp1 interface peer-group HOSTS
    neighbor swp2 interface peer-group HOSTS
    neighbor swp3 interface peer-group HOSTS
    neighbor swp4 interface peer-group HOSTS
    address-family ipv4 unicast
     neighbor HOSTS activate
     neighbor HOSTS default-originate
     neighbor HOSTS route-map STRATO4 in
     neighbor HOSTS route-map STRATO4 out
    exit-address-family
    address-family ipv6 unicast
     neighbor HOSTS activate
     neighbor HOSTS default-originate
     neighbor HOSTS route-map STRATO6 in
     neighbor HOSTS route-map STRATO6 out
    exit-address-family
   exit
   ```

   `bgpd` and `bfdd` must be on in `/etc/frr/daemons`, and the router must
   forward IPv4 and IPv6. It needs its own way to the outside, and the outside
   needs a route to the floating IPs through it. Other routers need the same:
   unnumbered sessions, or sessions to addresses if you name those in `links`;
   BFD; a default route to the hosts; and the hosts' single addresses accepted.
   To announce a private subnet, add it to the prefix lists.
3. **Hosts.** Add this to `/etc/strato/config.toml` on every host, with the host's
   own loopbacks, and restart the agent:

   ```toml
   [host_uplink]
   loopback = "10.255.0.1"
   loopback6 = "2001:db8:ff::1"
   links = ["fab1", "fab2"]
   ```

   Remove `ovn_encap_ip`, so that the hosts' tunnels use the loopbacks. A new host
   gets all of this from the installer; see
   [hosts with only routed links](../../docs/deployment/agents.md#hosts-with-only-routed-links).
4. **Site.** Give the site a range of uplink addresses. Then open the site's
   Uplink dialog, choose "Routed over BGP", and enter the hosts' AS number and a
   gateway address inside the floating IP range, such as `203.0.113.1/24`.

Within a minute or two every host has its sessions, and the Uplink dialog shows no
warnings. On a host:

```sh
vtysh -c 'show bgp summary'       # every link is Established
vtysh -c 'show bfd peers brief'   # every peer is up
ip route show table 4200          # the addresses that live on this host
ip -6 route show table 4200
```

On the router, `show bgp ipv4 unicast` lists each floating IP with the links of
one host as next hops.

If something does not work:

- **A link stays in `Idle` or `Connect`.** Check that it is up and has a link-local
  address on both ends, and that the two AS numbers differ.
- **The sessions are up, but VMs do not reach the outside in one family.** Look at
  `ip route show default` and `ip -6 route show default` on the host. A default
  route from DHCP, a router advertisement, or a static setting on another network
  wins over the one from BGP. Remove it, for example with `use-routes: false` in
  netplan's `dhcp4-overrides` and `accept-ra: false`.

### Running FRR yourself

With `manage = false` under `[frr]` the agent leaves FRR alone:

- Add `redistribute table-direct 4200` to your own config.
- Each project with an
  [announced private network](../../docs/architecture/networking.md#announcing-private-subnets-at-a-bgp-site)
  has another table, from 10001 to 14000. Add a `redistribute table-direct` line
  for each of those, in both address families, and the subnets to your outbound
  filter. `ip route show table all` on the project's gateway host shows the
  number.

### Upgrading from an older config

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
