# Networking

Strato's Linux networking is built on **OVN/OVS** through
[SwiftOVN](https://github.com/samcat116/swift-ovn). The control plane owns IPAM
and network desired state; agents realize it in each site's OVN deployment and on
each hypervisor. This page covers the deployment model, sites and topology
authority, link-local services, security groups, network ACLs, uplinks, floating
IPs, and BGP. Name resolution has its own page: [DNS](./dns.md).

::: info macOS
On macOS (development and testing) NICs use Virtualization.framework NAT. An
Apple NAT interface keeps its logical-network reference for project and site
placement and a unique managed MAC, but gets its address from host DHCP. It
reserves nothing from logical-network IPAM, has no security groups (explicit ones
are rejected, because NAT cannot enforce them), and is not registered in managed
DNS. QEMU/libvirt, Firecracker, and OVN capabilities are advertised only on Linux.
:::

## Deployment model

A SaaS control plane orchestrates customer-run **sites**. A site (availability
zone) is a group of hypervisors that share a routable underlay.

```
                    ┌─────────────────────────────┐
                    │        Control plane        │
                    │   (orchestration + IPAM)    │
                    └───────────┬─────────────────┘
                        WSS (agent dials out)
              ┌─────────────────┼─────────────────┐
        ┌─────┴─────┐     ┌─────┴─────┐     ┌─────┴─────┐
        │  Site A   │     │  Site B   │     │  Site C   │
        │ (OVN dep) │     │ (OVN dep) │     │ (OVN dep) │
        └───────────┘     └───────────┘     └───────────┘
```

Two planes are kept separate:

- **Control (control plane ↔ agent):** the agent dials out, so it works behind NAT
  with no inbound configuration. Orchestration never rides the data plane.
- **Data (hypervisor ↔ hypervisor):** OVN geneve tunnels between chassis encap
  IPs, which the underlay must make mutually routable.

Responsibilities:

| Owner | Owns |
| --- | --- |
| Control plane | IPAM, and the desired state of networks, routers, floating IPs, security groups, and DNS. It is not an OVN participant. |
| Site | One OVN deployment (NB, SB, `ovn-northd`), see [`deploy/ovn-central`](https://github.com/samcat116/strato/tree/main/deploy/ovn-central). The site is the OVN blast radius, and the southbound database stays off the WAN. |
| Network controller agent | The site's shared topology: switches, routers, NAT, ACLs, DHCP and DNS rows. One per site. |
| Every agent | Its own host: TAP devices, `iface-id` port binding, port-group membership of its ports, chassis bootstrap, and the host ends of link-local services. |

### Underlay

OVN needs chassis encap IPs to be mutually routable and does not build that
itself. Strato assumes a LAN or customer-provided routing within a site.

- Every chassis in a site needs an encap IP of the same family. The agent detects
  one from the default route, IPv4 first, then IPv6. In a site that mixes
  dual-stack and IPv6-only hosts, set `ovn_encap_ip` to the IPv6 address on the
  dual-stack ones.
- **MTU:** geneve adds 38–58 bytes; WireGuard under it adds another 60–80. On a
  1500-byte underlay with both, the VM MTU must drop well below 1400, or the
  underlay must run jumbo frames. If the underlay already encrypts, do not also
  enable OVN IPsec.

### Overlay

Tenant networks are OVN geneve logical switches joined by logical routers,
identical at every site type. Geneve carries OVN's logical metadata (datapath and
ingress/egress port), which VXLAN cannot.

## Sites and topology authority

A single logical switch that spans hypervisors needs one northbound database per
site. Every agent in a site connects to it and binds its own workloads' ports,
but exactly one agent, the site's **network controller**, writes shared topology.

- **Model.** `Site` rows group agents (`agents.site_id`) and carry
  `network_controller_agent_id`. Every network has a site
  (`logical_networks.site_id`); the scheduler places a VM only on that site's
  agents, and a VM whose NICs name networks at different sites is rejected.
- **Sync.** The controller's desired state carries every network of the site with
  `networksAuthoritative = true`. Other agents get an empty network list and
  `false`, and never create switches: a port whose switch does not exist yet
  fails and is retried after the controller's next pass. A mutation for any site
  member also nudges the controller.
- **Agent configuration.** `ovn_northbound` (default
  `unix:/var/run/ovn/ovnnb_db.sock`) and `ovn_remote` (southbound) point at the
  site's OVN central, `tcp:<host>:6641` and `:6642` in a multi-node site. For an
  `ssl:` northbound endpoint, `[ovn_northbound_tls]` carries the CA, client
  certificate and key, verification toggle, and SNI hostname. The section is
  rejected unless the endpoint is `ssl:`, and host preflight checks that the PEM
  files exist.
- **Agent image.** Hypervisors run `ovn-controller`, OVS, and FRR only. The agent
  image and `deploy/ovn-central` are based on Ubuntu 26.04 (OVN 26.03).

### Designating the controller

The first OVN-capable agent to join a site with no controller is designated
automatically, at registration and at `POST /api/sites/:id/agents/:agentId`. An
existing designation is never displaced. An operator changes it with
`PUT /api/sites/:id`; there is no automatic failover.

A site with no controller, or one whose controller is unavailable
(`SiteNetworkAuthority.resolve`), refuses work that nothing would realize:
VM and sandbox placement, `POST /vms/:id/start`, pinning a network to a populated
site, attaching a floating IP, and attaching a security group. The refusal is a
`409` (or a failed create operation) that names the `PUT /api/sites/:id` to fix
it.

- **Grace window.** Controller liveness is judged on heartbeat age against
  `SITE_CONTROLLER_OFFLINE_GRACE_SECONDS` (default 300), not the 60-second
  `Agent.isOnline` threshold, so a node reboot degrades to accept-and-converge. A
  capability regression (for example, the controller re-registering in user
  mode) gets no grace.
- **Host exemption.** When the unavailable controller is the workload's own
  host, the refusal is skipped: the workload and its topology author share a
  fate.
- **Reporting.** `SiteDetail` carries `networkControllerStatus`
  (heartbeat-derived, no grace) and `networkControllerIssue` (non-null exactly
  when work is refused). The Sites page shows both, the stale-agent sweep logs a
  warning naming the site, and every replica exports
  `strato_site_network_controller_up`. Registration re-validates a standing
  designation and hands the role back only when the site has another eligible
  member.
- The last member of a site may drop its own designation by leaving or
  deregistering.

### Handover fencing

A change of controller must not leave two topology writers, including a previous
controller with a pass still in flight. Each controller tenure has an **epoch**:
`sites.network_controller_epoch`, advanced by a database trigger from one
cluster-wide sequence whenever `network_controller_agent_id` changes, and never
lowered. The controller's sync carries it. The agent then:

1. **Claims** the epoch in `NB_Global.external_ids["strato:network-controller-epoch"]`
   with a compare-and-swap that never lowers a stored value. If a larger value is
   there, a successor has taken over: the pass writes no topology and reports its
   networks `blocked`. If the claim fails (NB unreachable), it writes nothing and
   reports them failed. The claim also records the site in
   `external_ids["strato:site-id"]`. A database that names another site isn't
   claimed: epochs only order the controllers of one site.
2. **Fences** every topology write: each OVSDB transaction carries a `wait`
   asserting that the NB still holds exactly this epoch, evaluated atomically
   with the writes. Once a successor claims, ovsdb-server rejects everything the
   old controller still sends, deletions included.

Per-host work is not fenced: a host's own VM ports, their port-group membership,
and its link-local service ports. The network-wide rows a controller writes while
attaching a VM (the logical switch and its `DHCP_Options`) are fenced.

#### Moving a host to another site

After `POST /api/sites/:id/agents/:agentId`, change `ovn_remote` and
`ovn_northbound` in the host's configuration to the new site's databases and
restart its agent. Until then, a moved host that is the new site's network
controller writes no topology, and the new site's networks are `blocked` with an
error that names the database's site. The old site's networks stay as they are.

A site's only host can bring its own databases along, without a configuration
change. Every agent reports which site its northbound database names. If that site
has no agents left, the controller's sync says so (`vacated_network_site_id`), and
the controller replaces the old topology with its new site's.

::: warning Agents from before this check
An older agent doesn't record its site and doesn't look at the record. A database
is protected once an updated agent has been the controller there, and only from
updated agents. Update the agents of both sites before you move a host, or stop the
host's agent before you assign it and start it again with the new configuration.
:::

::: warning Restoring the control-plane database
Epochs come from a sequence, so a site recreated against the same NB outranks
its predecessor. A database restored from backup can leave the NB holding a
larger epoch than any site row. Every network is then `blocked` on the controller
until the sequence is advanced past the stored value and the controller is
re-designated.
:::

## Networks and routers

- **Networks.** Every `LogicalNetwork` belongs to one project and one site. Names
  are unique within the project. Networks ride the sync as `DesiredNetworkState`
  entries, so topology is level-triggered from desired state, not a side effect of
  VM placement. The agent plans with the pure `NetworkReconciler`
  (`StratoAgentCore`) and applies through `NetworkServiceLinux`.
- **Reads during a pass.** The northbound client can fetch a whole table or one row
  by name. Where a pass has to look up a row by its UUID or its network, it keeps
  the table it read (`NorthboundPassReads`), so that the work grows with the number
  of networks and not with its square. A kept table only confirms that a row needs
  no change. Anything else reads the table again first. Work beside the pass, such as
  a VM's start or the gateway watch, always reads the table. Code that changes such a
  row in place has to call `forgetPassRead`.
- **Routers.** Networks of a project share one logical router, identified by
  `routerKey` (`project-<id>`), which gives cross-switch east-west routing and
  keeps two tenants off one router, so two projects may use the same subnet.
- **No-egress isolation.** A project's networks with `externalAccess = false`
  share a separate `-internal` router with no uplink, so their guests have no
  route to the internet. An egress and a no-egress network of one project
  therefore do not route to each other.
- **Naming.** OVN object names derive from UUIDs, never from user-chosen names
  (`OVNNaming`): switches are `net-<networkId>`, routers `lr-<routerKey>`.
- **Ownership.** Teardown identifies Strato's objects by the `strato-managed`
  external ID (switches also carry `strato-role`), never by a name prefix, so
  operator objects are never candidates. A tenant switch without the marker is
  still recognized by its UUID-derived name together with the description
  `Auto-created network for VM`.
- **Deletion.** Deleting a network removes its ports first, then its
  `DHCP_Options` rows and the switch once nothing is attached. A remaining
  workload port defers both to a later pass.
- **IPv6 first.** Every new network has an IPv6 `/64`: a generated ULA one, or the
  one you give. IPv4 is an option, on creation or later. Each NIC has one address
  row per family that its network had when the NIC was created. IPv6 is delivered
  by router advertisements and DHCPv6. See [Networks without IPv4](#networks-without-ipv4).

### Networks without IPv4

`subnet` and `gateway` are null on a network that has only IPv6. What differs:

- **IPv6 destinations need an IPv6 uplink.** For IPv4-only destinations,
  configure [NAT64](#nat64) at the site and enable the network's resolver.
  A LAN site with just IPv4 outside can provide translated access through its
  gateway hosts. It still cannot reach IPv6-only destinations.
- **IPv4-only features are refused.** Load balancers and floating IPs need an IPv4
  subnet. `privateObjectStorage` can be set, but does nothing until there is one
  and every NIC on the network has an IPv4 address. Until then the network
  reports `privateObjectStorageWarning`.
- **Adding IPv4** with `PUT /api/networks/{id}` works while NICs are attached.
  They keep their addresses, and new NICs get one of each family. IPv4 can't be
  removed again.
- **The router port's MAC** comes from the network's ID (`02:06:`,
  `NetworkRouterMAC`) and is stored in `router_mac`. Networks created with an IPv4
  subnet derive it from their IPv4 gateway. It must not change when IPv4 is added,
  because guests' IPv6 default route leads to the link-local address made from it.
- **Metadata** is at `fd00:ec2::254` only. A VM with `metadataSource: imds` whose
  NICs all lack IPv4 includes its user data from that address. Firecracker's MMDS
  answers over IPv4 only, so Firecracker VMs need IPv4 for metadata, and one with
  user data is refused without it.
- **Agents** need the `network/ipv6-only-v1` capability. An older agent would leave
  the network without a router, so creating one is a `409` that names the hosts to
  update. At a site that has such a network, a host with an older agent can't be
  moved in or become the network controller, and gets no workloads on that
  network. That stays so when the network gets IPv4, because an older agent
  would change the router's MAC. Existing networks are not affected.

A network without IPv6 is still possible in the API and the CLI
(`ipv6Enabled: false` with a `subnet`).

### NAT64

Set `nat64` in the site's uplink dialog or in the complete replacement document
for `PUT /api/sites/{siteId}/uplink`. Upgrade all agents at the site first.
Both enabled modes require `network/nat64-v1`. Agents apply changes on sync.

| Value | How a guest reaches an IPv4 destination |
| --- | --- |
| `off` (default) | It needs IPv4. Strato leaves DNS answers alone. |
| `gateway` | Tayga on the project's gateway host translates `64:ff9b::/96`. |
| `network` | The site's upstream translator handles traffic over the normal IPv6 uplink. Strato provides DNS64 only. |

For example, a LAN with an upstream translator can use this `uplink.json`.

```json
{
  "type": "lan",
  "gateway": "192.0.2.1/24",
  "gateway6": "2001:db8:10::1/64",
  "nat64": "network",
  "nat64Prefix": "2001:db8:64::/96"
}
```

```sh
strato site uplink-update "$site" --file uplink.json
strato site uplink "$site"
```

Keep any existing gateway host selections and routing settings in the file.
Only `network` accepts `nat64Prefix`. Use the prefix routed to the translator,
with zero host bits and length 32, 40, 48, 56, 64 or 96. It defaults to
`64:ff9b::/96`. Check upstream reachability separately. The agents cannot
monitor that translator. To run Tayga instead, remove `nat64Prefix` and set
`nat64` to `gateway`. On an IPv4-only LAN also omit `gateway6` and pass
`--clear-ipv6`. Setting `off` removes the managed routes and service.

#### DNS and reachability

The built-in resolver synthesizes AAAA answers in its catch-all forwarding
block only for networks with external access and no IPv4 subnet. Keep the
resolver enabled and configure working DNS upstreams. With the resolver off,
guests ask the configured DNS servers directly. Adding IPv4 to the network
turns off synthesis. In gateway mode synthesis waits for host address reports
and a ready gateway.

With native IPv6, an existing AAAA answer wins. On an IPv4-only LAN,
`translate_all` makes CoreDNS use the A record even for a dual-stack name.
An IPv6-only name then has no usable destination. Applications that use IPv4
literals need IPv4 or a CLAT in the guest. Guest DNSSEC validators can reject
synthesized answers. Tayga's strict well-known prefix policy excludes private
IPv4 destinations even when DNS returns a synthesized address. Pings larger
than the path MTU can go unanswered.

#### Gateway hosts

Install the agent's pinned Tayga binary and `iputils-ping`. Each eligible
host needs IPv4 internet access, a default IPv4 route, TUN, nftables and
systemd. Leave `192.168.240.0/20` free of other host routes and site pools.
The host masquerades that pool to its outgoing IPv4 address. External
services see the host as the source. Allow for this in accounting and limits.

- On `bgp` and `peered` sites the router's existing IPv6 path reaches the
  host kernel. Configure `gateway6` and provide IPv6 uplink addresses.
- On a LAN every host has the same isolated OVS bridge `br-nat64`, with no
  physical port. The kernel must support per-interface IPv6
  `force_forwarding`. The site switch `ls-nat64` connects a second gateway
  port of each project router to `64:ff9b:1:6464::1`. The port has a stable
  address in the reserved transit subnet. Explicit per-port SNAT separates
  projects even when they use the same guest addresses. Both gateway ports
  use the same chassis priorities and follow the same two-host moves.

`strato-nat64-firewall.service` loads `inet strato_nat64` before
`strato-tayga.service` installs the route. The rules restrict input from
the tunnel and bridge, block translated access to reported site host
addresses, and block new inbound traffic to the translator pool. The agent
watches for firewall reloads and stops its translator on restoration failure.
It starts the translator again once the rules are back. A routing rule refuses
guest packets to `64:ff9b::/96` that these rules haven't marked, so nothing is
translated while they are missing. The mark is `0x10000000`; don't use this bit
for anything else on the host.

Keep host address reports current as hosts join or change addresses. They
include IPv4 addresses on `lo`. Machines that aren't site hosts, such as a
separate control plane, aren't covered: translated traffic reaches their public
addresses like any other internet traffic.

Check **Agents → Tayga** and the site's uplink warnings. A failed tunnel
ping triggers a local restart and retries before the host loses gateway
eligibility. The agent looks for a loss every 3 seconds and for a recovery every
15, and tells the control plane about either at once. A move also moves native egress and resets open translated
connections. If every candidate fails, the existing bindings stay in place.
After you turn NAT64 on, a host whose agent is online keeps the gateways it has
until it reports whether Tayga works. DNS makes translated answers once every
host that can have a gateway has reported that it does.
The same 3-second watch checks for a usable IPv4 default route. Losing it
makes the host ineligible even when the tunnel still answers. A failed route
read alone does not trigger a move or establish recovery. During route loss
the agent keeps a working Strato-managed Tayga, even across an agent restart.
When the route returns, the agent checks forwarding, firewall rules and the
tunnel before reporting readiness. These checks cannot verify internet reachability.

The watch interval is not the outage. See [measured gaps](#measured-gaps) for how
long new connections fail after a lost route.

#### Moving the only LAN gateway with NAT64 enabled

For planned maintenance, explicitly authorize both hosts until you verify the
move. An ordinary replacement of `gatewayHostIds` immediately withdraws the old
host's translator from desired state and can interrupt new requests while OVN
catches up. Use that path for a revocation or a dead source.

Use `GET /api/sites/{siteId}/uplink` to read the current `uplinkRevision`.
Use the same endpoint with PUT for each step. Send the complete unchanged LAN
settings, including `type`, `gateway`, `gateway6` if present, and `nat64: "gateway"`.
Include the latest `uplinkRevision` and set `handoffDestinationId` to B's agent
UUID throughout. A and B below stand for their UUIDs.

1. Begin with A as the sole eligible host. Send `handoffPhase: "prepare"`
   and `gatewayHostIds: [A, B]`. Both hosts now have permission to translate.
   A stays preferred while B installs its policy and starts Tayga. Check B's
   host address exclusions, firewall, IPv4 default route, Tayga tunnel and
   overlay forwarding. Wait for B's NAT64 warning to clear and confirm that
   the existing gateway still works.
2. With the revision returned by step 1, send `handoffPhase: "place"`,
   `gatewayHostIds: [A, B]` and `handoffVerified: true` to confirm those checks.
   The controller now targets B while A keeps translating. If the selected
   host reports failed readiness, a healthy authorized alternative can take over.
3. Verify that OVN southbound binds **both** external and translation
   `chassisredirect` ports of every affected router to B. From a guest,
   establish fresh connections to a known IPv4 origin using its synthesized
   IPv6 address and separately its DNS name. Confirm the expected egress at
   the origin. Only then send `handoffPhase: "retire"`, `gatewayHostIds: [B]`,
   `handoffVerified: true` and the revision returned by step 2. The server
   also waits for current successful external gateway reports for all networks.
   It cannot check the translation mirror or guest traffic independently.

A restart preserves the phase. Read it back after a lost response. Each phase
has a five-minute deadline (`handoffDeadline`, Unix seconds). A controller
change, stale revision or expired plan blocks advancement. A conflict returns
409. Check placement and current settings before retrying. Expiry leaves the
explicit two-host authorization in force and performs no automatic retirement.
To cancel, issue an ordinary PUT with the current revision and the permitted
hosts, omitting all handoff fields. If both are healthy, verify the chosen
placement first. For immediate removal, do not wait for the handoff.

Open translated connections can reset on a move. Measure fresh requests every
200 ms in both directions alongside native IPv6 and peer controls. Correlate
responses with both bindings, the translator state and the origin address.
The one-second goal for fresh connections still needs lab validation.

#### Measured gaps

Measured on 2026-12-31 with Tayga 0.9.7 on two KVM hosts that were VMs on one
machine. One host was the network controller, the other the
gateway. The gap is the longest time without a successful new HTTP request.
The lost default route was measured on 2027-01-02 in the same lab.

| Event | LAN site | BGP site |
| --- | --- | --- |
| Tayga is killed once and restarts | 0.4 to 1.3 s | not measured |
| Tayga fails for good, until the gateway moves | 2.8 to 5.9 s | 4.4 s |
| The gateway host loses its IPv4 default route | 1.3 to 1.6 s | 3.7 to 4.4 s |
| The same, at the moment its agent restarts | 17.5 s (one run) | not measured |
| nftables restarts | 0.3 to 0.4 s | not measured |
| The gateway host loses power | 3.5 to 4.8 s | 3.4 to 3.6 s |
| The gateway host loses all BGP sessions | | 0.5 to 3.4 s |
| The BGP sessions of both hosts are reset | | 3.3 to 3.4 s |
| The gateway host or Tayga returns | none | none |

- Open translated connections survive a single Tayga restart, with a pause of
  about 1.7 s. Every gateway move resets them, also the move back.
- The agent reports a lost default route after 0.9 to 1.0 s at the LAN site and
  3.1 to 3.8 s at the BGP site. When the agent restarted at the moment of the loss,
  its report took 16.9 s of the 17.5 s gap. At the LAN site, the gateway moves back
  about 68 s after the route returns, without a gap.
- An agent that restarts while the route is missing keeps Tayga running. This was
  tested at the LAN site only.
- If Tayga fails on both hosts, the gateway stays where it is. Native IPv6 and
  floating IPs keep working.
- After a repair the agent tries Tayga again within about a minute. The gateway
  can take more than two minutes to move back, without a gap.
- DNS follows a change of the NAT64 setting within 16 seconds, and usually within
  20 seconds after NAT64 is turned on. Agents don't need a restart.
- A new address on a host's `lo` is protected on all hosts after 13 to 21
  seconds, with the next heartbeat.
- A reset of the BGP sessions can move gateways to the network controller and back
  ([#2313](https://github.com/samcat116/strato/issues/2313)).
- After a boot the firewall rules load about 2 s before the translated route
  exists.
- `network` mode was tested with a LAN's own translator and with a simulated one
  on another prefix.

#### Throughput

Tayga handles every packet alone, so it is much slower than native IPv6 and
costs CPU time on the gateway host. Each busy worker uses one core. Strato gives
it four workers, or as many as the host has cores if that is fewer.

Tayga alone between network namespaces on a Ryzen 9 8945HX, 1500 byte MTU:

| Workers | TCP, 1 flow | TCP, 16 flows | 64-byte UDP, 16 flows |
| --- | --- | --- | --- |
| 1 | 1.8 Gbit/s | 1.7 Gbit/s | 58,000 packets/s |
| 2 | 1.8 to 2.7 Gbit/s | 3.4 Gbit/s | 336,000 packets/s |
| 4 | 1.8 to 2.5 Gbit/s | 6.6 Gbit/s | 609,000 packets/s |
| 8 | 1.8 to 2.7 Gbit/s | 9.6 Gbit/s | 884,000 packets/s |

From a VM on the gateway host, one worker carried 1.2 to 1.3 Gbit/s. Four carried
4.2 to 4.6 Gbit/s up and 2.9 to 3.3 Gbit/s down with 16 streams. Native IPv6
carried 16 to 28 Gbit/s on the same path. No physical network card was involved.
Those measurements, and a site with three hosts, are still open in
[#2156](https://github.com/samcat116/strato/issues/2156).

### CIDR admission

Network create and update check sibling subnets and write in one transaction
under the project's network-mutation admission lock, taken before row, quota,
resolver, and DNS locks. IPv4 and IPv6 are checked independently within the
project. Load-balancer deletion takes the same project admission lock before its
row and cascade locks.

Floating IP pool create and site moves check and save under a transaction-scoped
`floating_ip_site_admission` lock for the destination site. Updates reload the
pool under a row lock after admission. This lock is separate from the per-pool
`floating_ip_pool` address-allocation lock. Pools are IPv4-only.

No tenant IPv6 subnet may overlap `fd00:ec2::/32`
(`NetworkResolverEndpoint.v6SpaceCIDR`), which holds the link-local service
addresses: `validateAddressing6` rejects a typed one and `makeULASubnet64` skips
it when generating. A stored subnet that overlaps it keeps running, but every
startup logs a warning naming the network, and any IPv6 edit of that network
returns `400` until it is moved. The NAT64 ranges `64:ff9b::/96` and
`64:ff9b:1::/48` are refused too. IPv4 has no such check: a tenant subnet inside
`169.254.0.0/16` is accepted and collides with the service addresses.

### MAC addresses and observed addresses

VM and sandbox NICs draw MACs from `MACAllocator`: the locally administered `02:`
prefix plus 40 random bits, stored as six lowercase colon-separated octets.
Uniqueness comes from `mac_address_allocations`, whose primary key spans both
interface tables; allocation redraws on conflict. Each interface table also has a
unique `mac_address` constraint. A database trigger releases the ledger row when
an interface is deleted, including by cascade. A startup audit reports duplicate
groups through a gauge.

`IPAMService` gives a new interface the address above the highest one that was in
use on its network, and starts again from the gaps when the range is used up. It
then takes the address that has been free the longest. Neighbors, including the
network's resolver, remember the MAC address of a deleted VM for minutes and send
it the replies for its address, so an address that was just given back would lose
its first seconds of traffic. Database triggers record each released address in
`released_addresses`, and the row goes when the address is used again.

IPAM's allocation (`vm_interface_addresses`) is what the control plane assigned.
What the guest actually configured is reported by the QEMU guest agent per MAC
and stored separately (`vm_interface_observed_addresses`), so the API and UI show
both. See [agent](./agent.md#qemu-guest-agent-qga).

### Convergence reporting

The agent reports the outcome of fabric reconciliation in
`ObservedStateReport.networks`, `.securityGroups`, and `.portMemberships`. These
say whether the agent's realization work succeeded, not whether packets flow.
Logical-network and security-group API responses expose the resulting
`conditions`.

- **Networks and security groups** are reported only by the site's topology
  authority; other agents send nil. The control plane checks the reporter before
  persisting. Network outcomes include topology, ACL, DHCP, and DNS failures. DNS
  write failures are attributed to the affected networks; zones have no
  observed-state row of their own.
- **Security groups across sites.** The control plane keeps one
  `SecurityGroupSiteObservation` per site that needs the group, derived from VM
  and sandbox NIC attachments and transitive remote-group references. The
  group's observed generation is the minimum across those sites, so one site's
  success cannot clear another's failure. An unused group has no authority work
  and no deadline.
- **Port membership** is reported by every workload host. Each result names the
  interface and its desired security-group set. The control plane checks
  placement and the current attachment set under the membership lock before
  storing the NIC's status and error.
- **Deadlines.** Network mutations and required security-group work get a
  convergence deadline; a mutation never shortens a longer one. The
  stuck-convergence sweep degrades work with no current acknowledgement by its
  deadline. A report for an older generation cannot erase a current failure;
  only current-generation success clears it.
- **Not covered:** per-host resolver and metadata failures. OVSDB server errors
  arrive from SwiftOVN as `OVNManagerError.operationFailed(String)` and are
  treated as transient.

## Configure a network from the CLI

Use `strato network create` to place a project network at a site. A new network
has a generated private IPv6 /64. Supply `--subnet6` for a prefix of your own,
optionally with `--gateway6`. Add `--subnet` for IPv4 as well, without which
guests can't reach destinations that have only IPv4. With `--no-ipv6` the network
has IPv4 only.

```bash
strato network create private --project "$project" --site "$site"
strato network create web --project "$project" --site "$site" \
  --subnet 10.2.0.0/24 --subnet6 fd42:1::/64 --no-external-access
strato network update "$network" --dhcp --lease-time 3600
strato network get "$network"
```

The lease time is in seconds. `--external-access` allows guests to use the
site uplink, and `--no-external-access` disables that access. Detach floating
IPs before disabling external access. Use `--name`, `--subnet` and `--gateway`
on update to change the network name or IPv4 addressing, or to add IPv4 to a
network without it.

When creating a VM, choose `--network <uuid>` or `--network-name <name>` and
optionally repeat `--security-group <uuid>`. For more than one interface,
pass only `--network-interfaces nics.json` for the networking options. The JSON
array defines one to eight interfaces in slot order.

```json
[
  {"networkName": "private", "mtu": 1500},
  {"networkName": "services", "securityGroupIds": ["94201474-b939-4963-bb3f-3863aae44b20"]}
]
```

Each entry takes exactly one of `networkId` or `networkName`. Replace the
example group UUID with one from the project.

### Replace a site's uplink and router addresses

Inspect the current settings with `strato site uplink "$site"` and
`strato site addresses "$site"` before making a change. Each update replaces
the entire configuration it targets. **Changing router addresses can drop
open connections.**

- `strato site uplink-update "$site" --file uplink.json` sets the uplink.
  For a dual-stack LAN the file could contain
  `{"type":"lan","gateway":"192.0.2.1/24","gateway6":"2001:db8::1/64"}`.
  Omitting `gatewayHostIds` allows every host to act as a gateway.
- `strato site addresses-update "$site" --file ranges.json` sets both router
  address ranges, for example
  `{"cidr":"192.0.2.16/28","cidr6":"2001:db8::1:0/112"}`.

For an IPv4-only configuration, omit `gateway6` or `cidr6` respectively
and pass `--clear-ipv6` alongside `--file`. To remove the whole uplink
configuration or both ranges, use `--clear` in place of `--file`.

When moving a floating IP pool with `strato floating-ip pool-update "$pool"
--file pool.json`, supply both `siteId` and `gateway` to retain the gateway.
To remove it, omit `gateway` and pass `--clear-gateway`.

## Link-local services

A logical switch publishes its link-local service addresses on OVN logical switch
ports of type **`localport`**. `ovn-controller` instantiates a localport on every
chassis and never forwards it across tunnels, so one address is published
site-wide and each guest reaches its own host. OVN answers ARP and neighbor
solicitation from the port's `addresses`, so the addresses need not be in the
switch's subnets.

Two services use one localport each, because they terminate in different
namespaces:

| Service | Per-network switch | Addresses | Terminates in | Localport |
| --- | --- | --- | --- | --- |
| Instance metadata | `metadataEnabled` | `169.254.169.254`, `fd00:ec2::254` | the network's chassis namespace `strato-md-<network-uuid>` | `lsp-<uuid>-metadata`, OVS marker `strato-role=metadata` |
| DNS resolver | `resolverEnabled` | `169.254.<hi>.<lo>`, `fd00:ec2:1::<index>`, from a per-network index | the host namespace | `lsp-<uuid>-resolver`, OVS marker `strato-role=resolver` |

Each service has two halves with different owners:

- The **localport row** lives in the shared northbound database, so only the
  site's network controller writes it, from `DesiredNetworkState.metadataEnabled`
  and `.resolverEnabled`. Each port is protected from teardown by its own
  service's silence: a sync with no opinion about one service does not remove the
  other's port.
- The **host end** (an OVS internal port on `br-int` with
  `external_ids:iface-id=<lsp>`) must exist on every host that runs a NIC on the
  network, including agents that may not write topology. Its input is the
  agent's own workload specs (`NetworkSpec.metadataEnabled` / `.resolverEnabled`),
  it converges before the topology-authority check, and it is removed when the
  last local NIC leaves the network.

Guests may send at most `[resolver] rate_limit_pps` packets per second (default
1024) to each service interface, policed on ingress with `tc`. A port whose limit
can't be set stays up without it, with a warning in the agent's log. Connections
to the S3 gateway don't count.

### Instance metadata

Guests read metadata over HTTP behind a mandatory IMDSv2-style token handshake.

- **Transport.** QEMU guests use the localport and namespace above. Firecracker
  VMs use MMDS, configured per opted-in NIC and refreshed by the agent on each
  sync; changing the per-NIC MMDS allow-list replaces the VMM process and
  restores the VM's desired power state.
- **Payload.** The control plane builds the per-VM document
  (`InstanceMetadataFactory.swift`), and `DesiredStateAssembler` attaches it to
  `DesiredVMState.metadata`. The agent keeps it in `MetadataStore` and serves it
  with no control-plane round trip. See [agent](./agent.md).
- **Listener.** One child process per namespace, started through
  `ip netns exec`, answers on both addresses and identifies the caller by source
  address within the namespace's network. Responses carry a hop limit of 1
  (`metadata_response_hop_limit`), so a guest cannot relay them off-box. The
  listener uses EC2's header names and paths, so cloud-init's Ec2 datasource
  works.
- **One namespace per network per chassis.** Overlapping tenant subnets are
  supported, so two guests on different networks can both be `10.0.0.5`. A shared
  namespace could not tell them apart. Source-address identification is sound
  only because VM ports carry `port_security`, which pins each to its allocated
  MAC and addresses.
- **Namespace health.** Convergence checks the namespace, not only the OVS
  interface row. The OVS database is on disk and `/var/run/netns` is tmpfs, so
  after a host reboot the row returns and OVN answers ARP while nothing
  terminates the address.
- **IPv6.** The IPv6 address is always added, also on IPv4-only networks. A guest
  can use it only on a network with IPv6, where it has a source address.
- **Metadata source.** New x86_64 QEMU VMs default to `metadataSource: imds`:
  the seed ISO keeps `meta-data` and `network-config` and includes user data
  from `/latest/nocloud/<per-VM capability>/user-data`. ARM64 QEMU and
  Firecracker VMs default to `iso`.

`PATCH /api/vms/:id` replaces a VM's annotations and SSH authorized keys. The
guest reads the annotations as instance tags. The values and the VM generation
advance in one transaction and the VM's agent is nudged, so
`MetadataStore` updates without recreating or rebooting the VM.

::: warning Key rotation inside a running guest
cloud-init does not re-read a rotated key in a running guest. A VM with
`metadataSource: imds` sees it on the next datasource run (a reboot, or
`cloud-init clean` and a re-run). A VM with `metadataSource: iso` keeps the
payload on its seed ISO.
:::

### The DNS resolver's host end

The resolver's host port stays in the host namespace, because a resolver must
forward and a chassis namespace has no egress.
One host-wide CoreDNS binds a server block per network address pair. See
[DNS](./dns.md#where-it-runs).

- Each port has its own routing table and an `ip rule` matching the resolver's
  source address, so replies leave by the right port.
- The port is fenced: forwarding off for both families (for IPv6 also an
  `ip -6 rule`, because the kernel uses the host-wide setting), loose
  `rp_filter`, `arp_ignore=1` / `arp_announce=2`, and `accept_ra=0`.
- The nftables table `inet strato_resolver` drops everything guests send to the
  host over these ports except DNS, ping, and neighbor discovery. Without it a
  guest could connect, at its resolver's address, to whatever on the host listens
  on all addresses, such as SSH. The agent loads the table before it creates the
  first port, removes it after the last one, and keeps it loaded as it does
  [at routed sites](#keeping-vms-away-from-the-hosts), from
  `/var/lib/strato/resolver-firewall.nft`. A host without `nft` runs its
  resolvers without the table and logs an error.
- On networks with `privateObjectStorage`, the same table leads connections to
  the S3 gateway's port to a proxy in the agent, which passes them on. CoreDNS
  answers the gateway's name with the resolver's IPv4 address. See
  [object storage](../deployment/object-storage.md#reach-it-from-networks-without-external-access).
- Loose `rp_filter` only works when `net.ipv4.conf.all.rp_filter` is not `1`.
  Agent preflight reports that; it does not change it.
- `external_ids:strato-resolver-addresses` records the addresses the interface
  was built for, so a re-indexed network is realized again.
- Resolver indexes are allocated fleet-wide from about 65,000 addresses.
  Exhaustion is a `409` on network create.

With the resolver enabled, the DHCP `dns_server` option is the resolver's
link-local address, and the network's `dnsServers` are the resolver's upstream
forwarders.

### How guests reach the addresses

None of the addresses is in the switch's subnets, so each needs an advertised
on-link route:

- **DHCP option 121** (`classless_static_route` on the network's `DHCP_Options`
  row) carries the IPv4 routes to every DHCP client that requests the option. It
  repeats the default route, because RFC 3442 makes a client that honors option
  121 ignore option 3. `router` stays set for clients that do not request 121.
- **The NoCloud `network-config`** (`CloudInitProvisioner.networkConfigYAML`)
  carries the IPv4 route for statically addressed NICs and the IPv6 route for
  every NIC on a network with IPv6. DHCPv6 has no equivalent of option 121, and
  a router advertisement cannot advertise a route to a localport.

Both are on-link routes with an explicit zero next hop (`0.0.0.0` / `::`).
cloud-init's `eni` and `sysconfig` renderers fail on a route without a gateway.
netplan, systemd-networkd, and NetworkManager install the IPv6 route.
NetworkManager also does so from the `sysconfig` files of RHEL 9 and its
relatives. Guests that apply those files with the old `ifup` scripts, or use
Debian's `ifupdown`, reject its next hop, so they can't reach metadata or the
resolver on a network without IPv4.

In the seed, one NIC per family carries the routes: the first that can. Option
121 is per network, so a VM with NICs on two metadata-enabled DHCP networks gets
the IPv4 route on both; either reaches a namespace that serves the VM.

Neither is retroactive for a booted guest. The seed is written at provisioning,
so an existing VM gets the IPv6 route on rebuild. Option 121 arrives with the
next lease, within one `lease_time` (3600 seconds by default).

Security groups cannot block these addresses. See
[the implicit link-local allows](#the-implicit-link-local-allows).

### The default route of a VM with several networks

One NIC per address family leads out: the first on a network with external
access, or the first NIC if no network has it. `NetworkSpec.externalAccess`
tells the agent. The other NICs offer a default route with a lower priority:

- **DHCP and DHCPv6:** the seed's `network-config` gives each of those NICs a
  route metric of its own above 2000.
- **Router advertisements:** a network without external access advertises its
  router with low preference (`router_preference=LOW`). The metric of the seed
  applies to these routes too.
- **Static addresses:** only the leading NIC gets a gateway, and the others
  ignore router advertisements.

A project's networks with and without external access are on separate routers.
So a NIC without external access also gets routes to the project's other networks
without it (`routed_subnets`). They are written once, when the VM first boots. To
reach a network that is created later, add a route by hand in the guest.

The advertised preference also reaches guests that are running. The rest comes
with the seed, which cloud-init applies at the first boot only. Set the route
metrics by hand in an older VM with several networks, in
`/etc/netplan/50-cloud-init.yaml` for Ubuntu.

## Ports of a VM that moves

A VM that live-migrates keeps its logical switch port. During the move the target
agent sets two of the port's `options`:

- `requested-chassis=<source>,<target>`: both chassis may bind it, the source as
  the main one.
- `activation-strategy=rarp`: OVN drops traffic from and to the port on the
  target until it sees the RARP that QEMU sends when the guest starts there.

When the guest has arrived the port requests the target alone, and when the
migration closes both options are removed. An agent only clears them while the
list names its own chassis, so a late cleanup cannot disturb the next move.
Releasing the VM on the source removes its TAP device and OVS port, never the
logical port.

For a moment the guest runs on the target while the port still belongs to the
source. OVN applies a floating IP's distributed NAT only on the port's own host.
Unless that is also the gateway host, the gateway would send the VM's packets from
the project's shared address, and the connections they are from would break. A
router policy per floating IP drops these packets instead (`strato-floating-ip` in
its `external_ids`), and TCP sends them again. The target's agent ends this moment
by itself, without the control plane.

On a switch with a localnet port, OVN tunnels all traffic of a port that requests
several chassis. The tunnel network's MTU has to be large enough for the
encapsulated frames, or large packets are lost during the move.

## Sandbox NICs

A VM's VMM runs in the host network namespace, so its NIC is a host TAP on
`br-int`. A jailed sandbox's Firecracker runs chrooted inside `strato-sbx-<id>`,
as a per-sandbox uid without `CAP_NET_ADMIN`, and can only open a TAP by name
from inside the jail. The device therefore has to exist in that namespace, owned
by that uid. The jail is described in
[sandboxes](./sandboxes.md#jailer-hardening).

Sandbox NICs go through `NetworkServiceLinux` and the same `NetworkOrchestrator`
as VM NICs, selected by a `NICPlacement` that the agent derives from the jail
plan.

- **Port names.** Sandbox ports are `sbx-<id>[-<n>]`; VM ports are
  `vm-<id>[-<n>]`. Switch lookup, DHCP options, addressing, and `port_security`
  are the same as for VMs.
- **Topology.** A veth pair straddles the namespace. The host end (`vth<digest>`)
  stays on `br-int`. The peer (`vtp<digest>`) moves into the namespace, where a
  TAP (`tap<digest>`, created `user <uid> group <gid>`) is spliced to it by two
  `tc` `matchall`/`mirred` redirects, both on the `ingress` hook. All three names
  are exactly 15 characters and derive from an FNV-1a digest, so create and
  teardown agree with no stored state.
- **Why not move a TAP into the namespace.** OVS loses a device that changes
  namespace: `ofport` becomes `-1`, `error` is `could not open network device`,
  and `ovn-controller` releases the `Port_Binding`, while the `Port` and
  `Interface` rows remain. The attach path therefore reads back `ofport` and
  `error` after `add-port`. `ofport` is not stable across a device's
  disappearance and return, and nothing caches it.
- **Teardown** is host-side only: remove the OVS port, delete the host veth end
  (which destroys the peer, the TAP, and the filters), and for NIC 0 delete the
  namespace. It needs neither `ip netns exec` nor the namespace, so it works
  after an agent crash and on create rollback. Namespace deletion belongs to
  NIC 0 because the namespace's lifetime is the jail's. The whole teardown derives
  from the sandbox ID alone, so an agent whose sandbox runtime has been
  deconfigured can still clean up.
- **MTU.** All three devices get `NetworkSpec.mtu`, as does a VM's host TAP, on
  every reconcile. OVS derives a bridge's internal-port MTU from the minimum over
  its other ports, so the first workload on a lowered-MTU network lowers
  `br-int`'s own MTU on that host.
- **Guest configuration is static.** The init reads the config drive's `network`
  block, matches the interface by MAC, sets address, prefix, gateway, and MTU per
  family, writes `/etc/resolv.conf` and `/etc/hosts`, and adds an on-link route to
  each resolver address. OVN DHCP options are still programmed, so an image that
  runs its own client gets a lease. See
  [sandboxes](./sandboxes.md#guest-networking).
- **Restore and fork.** A guest restored from another sandbox's checkpoint has
  that guest's MAC and address in memory. The host repoints the virtio device at
  this sandbox's TAP while loading the snapshot (Firecracker `network_overrides`,
  1.12 or later) and pushes the L3 configuration over the guest control channel,
  on the request that rotates the sandbox's identity. The guest removes the old
  addresses, sets the MAC with the link down, and applies MTU, addresses, routes,
  and resolvers. An agent whose Firecracker lacks `network_overrides` is refused
  for such a restore. A restore in place needs none of this, and keeps the TAP.
- **What the re-address does not cover.** The flush removes every non-link-local
  IPv6 address but only the primary IPv4 address, and a fork runs briefly with
  the source's MAC and IP before it is re-addressed. In both cases
  `port_security`, programmed from the fork's own allocation before the veth goes
  live, drops the frames.
- **Host requirements.** iproute2's `ip` and `tc`, and the kernel modules
  `sch_clsact`, `cls_matchall`, and `act_mirred`. Both binaries are resolved from
  a fixed list of absolute paths, not `PATH`. Without `tc` a host still runs
  sandboxes but refuses NICs.
- **Refusals.** A networked sandbox is refused on an unjailed agent and when the
  attachment is not a TAP (for example with `network_mode = "user"`).
- **Capability.** A sandbox `NetworkSpec` reaches only a host that advertised
  `sandboxNetworkingCapable` at registration (OVN, the jailer, and a guest image
  that configures the interface), and a sandbox with a NIC is placed only on such
  a host.

## Security groups

Security groups are stateful, NIC-level firewalls, realized as OVN ACLs on port
groups.

### Model

- **`SecurityGroup`** rows are project-scoped with names unique per project.
- **`SecurityGroupRule`** rows are immutable (edit = delete and recreate), at
  most 100 per group. A rule has a direction (`ingress`/`egress`), an ethertype
  (`ipv4`/`ipv6`), an optional protocol (`tcp`/`udp`/`icmp`) with a destination
  port range (ICMP: type and code), a peer that is a CIDR or another security
  group of the same project, and an optional `log` flag. Every rule mutation
  advances the group's `generation`.
- **Default group.** Every project has a `default` group that cannot be deleted
  or renamed. Its rules are editable and start as: allow all ingress from the
  group itself, allow all egress. Every VM and sandbox NIC belongs to at least
  one group: create attaches the default group when the caller names none, and
  detach refuses to empty a NIC's set.
- **Deletion** is refused with `409` for the default group, a group referenced
  by another group's rules, and a group attached to any VM or sandbox NIC.
- **Sandbox NICs** use `sandbox_interface_security_groups`, on the same terms as
  VM NICs. Attaching to a sandbox requires its host to advertise sandbox
  networking and its site's topology authority to be available.
- **When filtering is inert.** `VMDetail.securityGroupsEnforced` and
  `SandboxDetail.securityGroupsEnforced` are false when nothing would write the
  site's ACLs (no usable controller), and nil for an unplaced workload. They
  share one resolution with the attach/detach check
  (`SecurityGroupService.realization`).

### Wire

- `DesiredStateMessage.securityGroups` carries the groups the receiving agent's
  topology needs: groups attached to in-scope VM and sandbox NICs plus the
  transitive closure of rule references. Nil means no opinion, never "remove all
  port groups".
- `NetworkSpec.securityGroupIds` carries each NIC's membership. A nil list marks
  the port unmanaged: it joins no group, the drop group included.

### Enforcement

- **One port group per security group**, named `pg_<uuid-hex>`. OVN's generated
  `$pg_…_ip4` / `_ip6` address sets implement group-reference peers.
  `SecurityGroupACLBuilder`
  (`agent/Sources/StratoAgentCore/SecurityGroupReconciler.swift`) builds one
  tier-2 `allow-related` ACL per rule at priority 1002.
- **`pg_strato_drop`** is one group per site that holds every managed port. It
  provides the default deny: tier-2 drops of `ip` in both directions at priority
  1001 (ARP is not `ip`), and tier-0 allows for DHCPv4/v6, IPv6 ND/RS/RA, and MLD
  at 1002. MLD is asymmetric: a port may send Reports and Dones (ICMPv6 types
  131, 132, 143) and may only receive Queries (130), so no guest can win querier
  election on the shared segment.
- **ICMP from the router itself.** OVS loses the connection state of echo replies
  and TTL-exceeded errors that a logical router makes, so they would hit the
  default drop. A tier-2 `allow` on `pg_strato_drop` at 1002 lets them in only when
  conntrack hasn't classified them. Unsolicited ones from the network always are,
  so they stay blocked.
- **Logging.** A rule with `log` sets the ACL's `log`, `severity` (`info`), and
  `name` (from the rule ID). The drop group's ACLs are never logged. There is no
  ACL meter, so a chatty logged rule has no rate limit.
- **Revisions.** `dropGroupRevision` (7) and `aclSchemaRevision` (3) are stamped
  on the rows. When the code's value differs from the stored one, the authority
  rewrites the ACLs without waiting for a rule edit. `needsACLRewrite` never
  replaces an observed generation newer than its plan.
- **Ownership.** Port groups and ACLs are written only by the site's network
  controller: a generation-stamped full replace of a group's ACL set, with
  teardown of managed groups that are no longer desired. Membership is converged
  by every agent for its own ports, on each sync and at port creation. A port
  whose group does not exist yet waits on `DependencyPendingError`, so a managed
  NIC never starts unfiltered.
- **Floating IPs** need no special rule: `to-lport` ACLs see the post-DNAT
  destination and the external source, so an ordinary CIDR ingress rule opens a
  service.
- **Group-reference peers** match only addresses OVN knows from the ports'
  `addresses`.

### The implicit link-local allows

The drop group carries six tier-0 `allow-related` egress ACLs at priority 1003:

- instance metadata: `169.254.169.254:80` and `[fd00:ec2::254]:80`;
- the DNS resolver: `169.254.0.0/16` and `fd00:ec2::/32`, each on udp/53 and
  tcp/53.

Every managed port is a member of the drop group, so these apply whatever
security groups a NIC has, and no rule can override them. Tightening the
`default` group's egress does not cut off metadata or DNS. Private object storage
has no such allow and needs a rule.

- **Egress only and stateful.** Replies return on connection-tracking state.
  There is no standing `to-lport` allow, which would admit unsolicited traffic
  from those addresses to every managed port.
- **Ports only.** Metadata is opened on TCP/80 and DNS on port 53, not the whole
  address.
- **Site-wide.** The allows also apply to ports whose network has the service
  off. No localport answers there, so the traffic goes nowhere.

::: warning If the network controller is unavailable
The allows are written by the site's network controller. While it is stale or
unhealthy they can be missing for every port of the site, and guests in a
restrictive security group then cannot resolve names.
:::

### The per-instance kill switch

`VM.metadataEnabled` (default on) denies one VM the metadata service. It travels
as `InstanceMetadata.serviceEnabled` and is enforced twice:

- **The listener refuses the caller** (`MetadataResponder`) after identifying it
  and before the token handshake, with the same `404` an unknown address gets.
  This needs no port group, so it also holds for an unmanaged NIC. Disabling the
  service revokes sessions the guest already has. A disabled instance stays
  indexed, so its addresses still resolve as its own.
- **An ACL drops the packets.** Ports of disabled VMs join a second site-wide
  port group, `pg_strato_no_metadata`, whose two tier-0 ACLs (one per family) drop
  everything to the metadata addresses at priority **1004**, above the allow at
  1003. No tenant rule reaches that priority. The action is `drop`, not `reject`.

The group and its ACLs are written by the topology authority. Each agent adds its
own VMs' ports, in the same pass that joins a port to its security groups and at
port creation.

Editing the switch does not advance the VM's generation. `MetadataStore` applies
it at an equal generation, membership converges on every sync, and the update
nudges the VM's agent directly.

Sandboxes have no metadata document, so the switch does not apply to them. The
hop limit and the token requirement are fleet-wide, not per instance.

## Network ACLs

A network ACL (NACL) is the stateless, network-level complement to security
groups. One optional **`NetworkACL`** attaches to a `LogicalNetwork`. Its OVN ACL
rows attach to the network's logical switch, so they apply to every port. A
network has no ACL until an operator creates one.

### Model and API

- **`NetworkACLRule`** rows are immutable. Ingress and egress have independent
  rule numbers from 1 to 32766; lower numbers run first. A rule has an `allow` or
  `deny` action, an address family, a source CIDR (ingress) or destination CIDR
  (egress), and optional `tcp`/`udp` ports or ICMP type and code. An ACL holds at
  most 100 rules.
- Both directions have an implicit default deny. An ACL without rules blocks all
  IP traffic that system services don't need. Deleting the ACL removes
  network-level filtering; security groups stay in force.
- The API is `GET`/`POST`/`DELETE /api/networks/{networkId}/acl`,
  `POST /api/networks/{networkId}/acl/rules`, and
  `DELETE /api/networks/{networkId}/acl/rules/{ruleId}`. It uses the network's
  `network:read` and `network:update` permissions.
- Every rule mutation advances the ACL's generation and the network's. Deleting
  the ACL advances the network's generation in the same transaction.

### Wire, authority, and OVN tiers

`DesiredNetworkState.networkACLs` is nil for "no opinion", `[]` to remove managed
switch ACLs, and a one-element list with the full policy. Only the site's network
controller writes the rows.

Switch ACLs and port-group ACLs are composed with OVN tiers and `pass`, because
with priorities alone the highest matching verdict would let one layer bypass the
other:

| OVN tier | Owner | Behavior |
| --- | --- | --- |
| 0 | System services | Terminal DHCP, IPv6 control, metadata, and resolver allows; metadata kill-switch deny |
| 1 | Network ACL | API `deny` becomes `drop`; API `allow` becomes `pass`; unmatched IP traffic drops |
| 2 | Security group | Stateful `allow-related` rules and the managed-port default drop |

Rule number `n` maps to OVN priority `32767 - n`; priority 0 is each direction's
default drop. An `allow` maps to `pass`, so a new flow must satisfy both the NACL
and the NIC's security groups.

Before attaching tier-1 policy, the authority checks in OVN that every planned
security-group ACL carries the current `aclSchemaRevision`.

Replacing a policy is staged so that it fails closed, because opposite verdicts
at one priority have undefined order in OVN:

1. Attach temporary priority-32767 drops in both directions.
2. Remove old positive verdicts, then old drops.
3. Attach the new default drops, explicit drops, and positive verdicts.
4. Remove the temporary drops and stamp the switch with the completed
   generation.

An interrupted replacement can deny a permitted flow for a while but cannot open
a blocked one. The temporary drops have their own managed row kind and are reused
across retries. Teardown removes only ACLs with Strato's network-ACL ownership
markers.

::: warning Established connections
NACL rules create no connection-tracking state, but tier-2 `allow-related` does,
and OVN lets established return traffic bypass other ACLs. Editing a NACL
therefore applies to new packets and cannot block the return side of an
established connection.
:::

## Uplinks and external access

### SNAT egress

A network with `externalAccess` gets outbound connectivity by SNAT on its
project's router. The router connects to the provider network through a switch
with a `localnet` port on a configured physnet, a gateway router port, and a
default route. The agent binds the gateway port to chassis with `Gateway_Chassis`
rows, because OVN programs centralized SNAT only on the chassis that holds the
gateway port.

The uplink needs a dedicated external address that no host owns, since the OVN
router port claims it. It comes from the site's
[uplink addresses](#one-uplink-address-per-project), or from
`[ovn_uplink] external_cidr` in the network controller's agent config. Without
either, routers and east-west routing work and `externalAccess` has no effect.

**Both families.** An `externalAccess` network contributes a SNAT subnet for each
family it has. IPv6 needs one because router advertisements give guests an IPv6
default route. The uplink takes an optional `external_cidr6`/`gateway6`
pair: a second address on the gateway port, the IPv6 SNAT address, and a `::/0`
route. The families reconcile independently. With an IPv4-only uplink the IPv6
SNAT rule is skipped with a warning and IPv6 egress does not work.
`external_cidr` is required either way, because the gateway port's MAC derives
from it.

### The uplink bridge on every host

OVN handles a floating IP on the host that runs the VM, so every host needs its
own connection to the outside network. `HostUplinkPlan` compares the host with
what is asked for on every sync, before the topology-authority check:

- It creates the provider bridge, maps it in `ovn-bridge-mappings`, and attaches
  the card from `[host_uplink] interface`. Without that setting, the operator
  attaches a card. The physnet name must be the same on every host of a site.
- It sets `ovn-monitor-all=true` unless the operator has set a value. Without it,
  a host can keep answering for a floating IP whose VM has moved away.
- A host asks for this when its site has uplink settings, or when it has
  `[ovn_uplink]` or `[host_uplink] interface`.
- The agent never attaches a card that carries an address or a route, or that a
  bond, VLAN, or Linux bridge uses. If an attached card gets an address later,
  the agent takes it off the bridge.
- On a host with one card, an operator moves the card and the host's addresses to
  the bridge with `strato-agent host-uplink move`. See
  [Hosts with one network card](../deployment/single-nic-ovn.md).
- A physnet that an operator has mapped to another bridge is left alone.
- The `site_uplink` dependency says whether the host is connected, and why not.
  The site's uplink settings repeat it as a warning. It does not affect
  placement: a VM on such a host runs, but its floating IP does not work.
- What the agent adds is marked in OVS (`strato-uplink-*` in `external_ids`).
  Once nothing asks for an uplink, it removes exactly that, and takes down a card
  that was down before. Its bridge stays while it has another port, an address, a
  VLAN, or another mapping.

### One uplink address per project

Every project with external access at a site has a router, and a router needs its
own address there. Routers that share one also share the MAC derived from it, so
the provider bridge sends replies to whichever router spoke last.
`external_cidr` holds a single address, which is enough for one project. For
more, give the site a range with `PUT /api/sites/{id}/uplink-addresses`.

- `SiteUplinkAddressService` assigns one address (and one from the optional IPv6
  range) to each project that has a network with external access there. The
  project keeps it until its last such network goes. A network that would need
  an address when none is free is refused with `409`.
- Desired state carries the address on each network. The agent uses it for the
  gateway router port, its MAC, and the SNAT rules. An IPv4 address outside the
  uplink subnet, or equal to the gateway, is an error on the network, as is such
  an IPv6 address on a network with IPv6. IPv4 keeps working when only the IPv6
  address is wrong.
- An address can go to another project as soon as it is free. The agent takes
  obsolete routers off the uplink before it sets up any router.
- The range must be free on the provider network. With a range, no router uses
  `external_cidr`. The range may lie inside a floating IP pool: neither side
  assigns what the other has.
- Without a range the routers use `external_cidr`. The site's uplink addresses
  then carry a `warning`, and networks report `uplinkWarning` once a second
  project at the site has external access.
- Set the IPv6 range too when the uplink has `external_cidr6`. Without it the
  routers share that address.
- While the site's network controller lacks the `network/uplink-addresses-v1`
  capability, networks report `uplinkWarning` and no `uplinkAddress`.

### Uplink settings of a site

What all hosts of a site must agree on is set once, with
`PUT /api/sites/{id}/uplink` or the Uplink dialog on the Sites page: the outside
network's gateway for IPv4 and optionally IPv6, the uplink type, and which hosts
may be gateway hosts.

- Every agent of the site gets the settings in its desired state, not only the
  network controller. A change needs no restart.
- They replace the prefix and next hop from `[ovn_uplink]` for both families.
  Without an IPv6 gateway in the settings, routers get no IPv6 uplink even when a
  host has `external_cidr6`.
- With settings and a range of uplink addresses, a host needs no `[ovn_uplink]`
  section. Without a range, the network controller still needs `external_cidr`.
- The range must lie inside the gateway's subnet. Routers and floating IPs never
  get the gateway's address.
- An agent without the `network/site-uplink-v1` capability keeps its own
  configuration, and the site's settings name it in a warning.

The uplink type is LAN (the default), `bgp`, or `peered`. The last two are
**routed sites**.

### One uplink switch per site

Routers with an uplink address of their own join one logical switch,
`ls-uplink`, whose only link to the provider network is the localnet port
`ln-uplink`.

- A router without its own address gets an external switch to itself
  (`ls-ext-<router key>`), because routers that share an address and MAC cannot
  be on one switch. A site without a range has one external switch per project.
- A router that already has its own switch stays there when the site gets a
  range, and takes its new address there. Projects added later join `ls-uplink`.
  On a LAN the two layouts work side by side. Removing the range puts every
  router back on its own switch.
- On each router on `ls-uplink`, `dynamic_neigh_routers=true` makes it ask for
  another router's MAC only when needed, and
  `always_learn_from_arp_request=false` stops it storing the sender of every ARP
  request. In a lab with 32 projects OVN stored 6 learned addresses with the
  second option and 1,469 without. `mac_binding_age_threshold=120` forgets a
  neighbor not heard from for two minutes.
- `nat-addresses=router` on the switch ports makes the host that a floating IP
  moved to announce it.
- The switch has the role `uplink`, not `external`.
- A logical switch named `ls-uplink` that Strato did not create is an error on
  the networks that need it.

#### Moving existing routers to the uplink switch

An operator starts a move for a site with
`POST /api/sites/{id}/uplink-addresses/move` or from the uplink addresses on the
Sites page; see
[the steps](../deployment/agents.md#moving-a-site-to-the-shared-uplink-switch).
The control plane counts the requests and sends the count as
`uplink_move_attempt`. The network controller
(`NetworkServiceLinux+UplinkMove.swift`) then handles one router at a time, last
in its pass:

1. It leaves the router alone when the move would lose something an operator set
   on the old switch (an ACL, another VLAN tag), or when the router's uplink
   address does not answer now, because the result could not be checked.
2. It notes which of the router's uplink and floating IP addresses answer an ARP
   probe from the provider bridge. The probes have no sender address.
3. One OVSDB transaction moves the router's switch port from `ls-ext-<key>` to
   `ls-uplink` and marks the old switch `checking`. The port, the router, and its
   NAT rules stay the same rows.
4. When the gateway host has applied that, the same addresses must answer. A
   floating IP whose VM has stopped since is left out.
5. If they answer, the old switch is removed. If they don't within 5 seconds,
   another transaction moves the port back, and no other router moves for this
   request.

Progress is stored in the old switch's external IDs. An agent that starts, or
becomes the network controller, first finishes a router marked `checking` with
the same check. The agent reports the result per network as `uplink_switch`.

At a BGP or peered site routers move by themselves, because hosts announce only
what is on `ls-uplink`. The network controller moves each router once it has an
address of its own, before it sets up what the hosts announce, without probing.
It still leaves alone a router that would lose something an operator set, or
whose VLAN tag differs from `ls-uplink`'s, and retries on every pass. The site's
uplink settings name the projects that are not announced, with the reason.

### Routed sites

At a `bgp` or `peered` site the provider bridge has no network card. Each host's
kernel routes between the bridge and the host's upstream links, so
`HostUplinkPlan` sets up more than at a LAN site:

- The bridge has the site's gateway address and the same MAC on every host
  (`other-config:hwaddr`, derived from the gateway's address). Ranges outside the
  gateway's subnet get a route to the bridge with `proto 83`.
- Routers have `/32` and `/128` uplink addresses, so OVN sends everything to the
  gateway. Their default route names its `output_port`.
- The kernel forwards IPv4 from the bridge and the upstream links only. The links
  are those in `[host_uplink] links`, or else those of the default routes.
  Reverse-path filtering is loose there. Connections are spread over equal routes
  by their ports too.
- IPv6 forwarding is host-wide. Before turning it on, the agent sets
  `accept_ra=2` on devices that listen to router advertisements, and adds a rule
  that forwards nothing from the DNS resolver's ports
  (`ip -6 rule`, `iif <port> prohibit`).
- Tunnels to other hosts use `[host_uplink] loopback`, so they survive the loss
  of a link. `ovn_encap_ip` in the config wins. At a BGP site FRR's config adds
  the loopback to the host.
- A host that has an address or its default gateway inside one of the site's
  ranges is refused, and so is a card on the bridge.
- The agent reads the `nftables` rules of the forward hook (which `iptables` uses
  too) and traces a new connection through them. If it is certain to be dropped,
  the host's `site_uplink` dependency names the chain. Docker, ufw, and firewalld
  do that by default. The agent does not change their rules.
- Undoing restores what the agent changed, except host-wide settings: IPv6
  forwarding with `accept_ra`, `all.send_redirects`, and the multipath policy.
- When a LAN site becomes routed with the same gateway address, the agent
  announces the new MAC, and outside traffic is back after about a second. The
  other way round, routers may keep the old MAC until it expires after two
  minutes.
- `[host_uplink] path` names how traffic leaves the host. `kernel` is the only
  value.
- A Linux bridge or veth device that is an upstream link must be named in `links`
  when it does not carry the default route.

#### Keeping VMs away from the hosts

At a routed site the host's kernel forwards VM traffic, so a VM could connect to
whatever listens on any host. The agent loads the nftables table
`inet strato_uplink` before it opens that path, and does not open it when that
fails.

- The host drops everything the site's address pools send to it, over any link.
  It still answers ping and neighbor discovery on the pool's gateway address, and
  accepts replies to connections it opened.
- Two kinds of forwarded traffic count as reaching the host: connections it
  redirects (such as ports published by Docker), and connections to a Linux
  bridge or `veth` device that is not one of its uplinks.
- Packets from the provider bridge whose source is not in the pools are dropped.
  From a subnet that its project announces, replies pass; a connection that a VM
  opens from its private address does not.
- Other tables stay as they are. A drop in one nftables table is final, so other
  rules cannot let through what this table drops.
- The rules are saved in `/var/lib/strato/uplink-firewall.nft`. The unit
  `strato-uplink-firewall.service` loads them before the host has a network and
  again after `nftables.service` is reloaded or restarted. The agent also watches
  for changes and restores the rules. Without systemd the host has no rules
  between its start and the agent's.
- Do not masquerade the pools: rewriting the source of VM traffic to the host's
  address hides from other hosts that a VM sent it.
- `nft list table inet strato_uplink` shows how many packets each rule dropped.

### Gateway hosts

Traffic from VMs without a floating IP leaves through one host per project, the
project's gateway. At a site with uplink settings and three or more usable
gateway hosts, the network controller binds each project router to three of them
in priority order (`GatewayChassisPlan`). OVN uses the first it can reach and
fails over by itself.

- **Two hosts.** OVN cannot fail over between two, because the survivor looks
  isolated to itself. Each router is bound to one host, and the network
  controller's agent moves it (`GatewayHostWatch`):
  - The router `lr-gateway-probe` is bound to both hosts and carries no traffic.
    It makes OVN run BFD on the tunnel between them. The agent reads the result
    every second and moves the gateways when the other host stops answering.
    They go back after that host has answered for a minute.
  - Before it takes over at a LAN site, the agent checks on the outside network
    whether the router's address still answers. If it does, the other host has
    only lost its tunnels, and the gateway stays there.
  - At a BGP site, it asks FRR whether this host still has a session. Without one,
    this host is the one that is cut off, so the other host gets the gateways.
  - At a peered site the BGP session is with the other host, not an independent
    router. For the optional takeover protection, configure an independent
    IPv4 router as `[host_uplink] peered_gateway_witness` on each possible
    network controller. It must be directly attached to the actual peering
    LAN, independent of both Strato hosts and their shared address; a default
    route is neither required nor inferred. The agent requires a fresh ARP
    reply addressed to its own peering IPv4 address and MAC before taking
    another host's unreachable gateway. If the configured witness is invalid,
    cannot be observed, or does not answer, the binding stays where it is and
    the agent retries, even if the remote host has genuinely failed.
    Without this setting, historical tunnel-only failover remains enabled
    (the agent warns), including the ambiguity of a locally cut-off host.
    A router's ARP reply proves local L2 reachability, not end-to-end routing
    or the other host's death; peer-only partitions are still ambiguous.
    See [peered gateway witness](../deployment/agents.md#peered-gateway-witness)
    for prerequisites and testing before enabling this protection.
  - On two KVM hosts at a LAN site, a power cut of the gateway host interrupted
    traffic for 5 seconds and a normal shutdown for 8. See
    [measured outages](#measured-outages-at-a-bgp-site) for a BGP site.
  - The other host keeps its gateways when the network controller's host fails.
  - This needs the agent on the network controller's host, not the control plane.
- **Which hosts.** The control plane sends the hosts that can carry traffic in
  `DesiredSiteUplink.gateway_hosts`. A host needs a working uplink, which its
  agent checks every 15 seconds, including the card's link. After a failure it
  must work for a minute before the host is used again. Forcing an agent offline
  takes its host out. An agent that is only disconnected changes nothing. A host
  that is gone for good keeps its place until its agent is forced offline or
  deregistered.
- **A host that loses its routers.** At a BGP site a host without any BGP session
  has no working uplink, even if its links and tunnels are up. Its agent looks
  every 3 seconds and tells the control plane at once, which matters when the
  tunnels use another network (`ovn_encap_ip`). When every host loses its
  sessions, the gateways stay where they are. At a peered site the agent only
  probes the upstream router before a local gateway takeover; this is not a
  periodic uplink-health report.
- **Which order.** Each router ranks the hosts by a hash of its own key and the
  host's OVN name. A host that joins or leaves moves only the projects it takes
  or had.
- **The network controller's host comes last.** The OVN databases run there, and
  a host that has lost its connection to them cannot take over a gateway. A site
  with two hosts therefore sends everything through the other one.
- **A second failure** is not covered until the first host is back or forced
  offline. Force a host that stays down offline.
- Routers without an uplink address of their own share one address and MAC, so
  they all use the same host.
- When no host is usable, the gateways stay where they are.
- Open connections can break when a gateway moves, because the new host does not
  know them. In the BGP lab, connections that VMs had opened continued after every
  move.
- The uplink settings show each project's current gateway. `ovn-northd` writes
  it to the router port (`hosting-chassis`), and the network controller reports
  it as `ObservedNetworkState.gateway_chassis`.
- An operator's own `Gateway_Chassis` rows are left alone.
- A site without uplink settings has one gateway, the network controller's host.
  Before you take that host down, move the controller role to another host.

### Removing the uplink

At a site without uplink settings, removing `[ovn_uplink]` from the config and
restarting the agent tears down what it realized: SNAT and floating IP rules, the
default routes, the gateway router port, and the external switch. The uplink
switch goes with the last router on it. Networks that ask for egress report that
no uplink is available.

Two cases keep the live uplink: an invalid `external_cidr`, and a gateway port
bound to another chassis. A bridge or mapping without the agent's
`strato-uplink-*` marks is left in place. To remove one by hand:

```bash
ovs-vsctl get open_vswitch . external_ids:ovn-bridge-mappings
# Only if physnet-strato:br-ex is the whole value; otherwise set it to the rest.
ovs-vsctl remove open_vswitch . external_ids ovn-bridge-mappings
# Only if nothing else uses the bridge. This cuts any NIC attached to it.
ovs-vsctl del-br br-ex
```

### Reaching private subnets from outside

A project's router forwards from the uplink to its networks as well as the other
way, so a host outside can use a VM's private address once your own router knows
the way. A BGP site can
[announce the subnet](#announcing-private-subnets-at-a-bgp-site). At any other
site, add a static route for the network's subnet with the network's
`uplinkAddress` as the next hop, and `uplinkAddress6` for its IPv6 subnet. For
example, on a Linux router:

```bash
ip route add 10.20.0.0/24 via 192.168.1.209
ip -6 route add fd12:3456:789a::/64 via 2001:db8::d1
```

- Networks without external access have no router on the uplink and stay
  unreachable.
- Security groups apply to this traffic. SNAT does not: replies carry the VM's
  private address.
- At a site without a range the next hop is `external_cidr`, and only one project
  can be reached.
- Two projects may use the same IPv4 subnet, but outside there is one route per
  subnet, so only one of them can be reached. Generated IPv6 subnets are unique.

## Floating IPs

A floating IP is an external IPv4 address attached to a VM NIC with an IPv4
address, or to a load balancer.

- **Pools.** A `FloatingIPPool` has an external IPv4 CIDR, an optional gateway to
  exclude, a site, and an owning organization or folder. Its name is unique
  within that owner. Creating one needs `agent:createFloatingIPPool` on the owner; reading
  and managing it use the owner's `org:read`/`org:update` or
  `folder:read`/`folder:update`.
- **Addresses.** A `FloatingIP` belongs to a pool and a project.
  `IPAMService.allocateFloatingIP` takes the lowest free address under a per-pool
  advisory lock. Deleting a NIC detaches its floating IP; it does not release it.
- **API.** `/api/floating-ip-pools` and `/api/floating-ips`, with
  `POST :id/attach` and `:id/detach`. The actions are `floatingip:create`,
  `read`, `list`, `update`, `release`, `attach`, and `detach`. `PUT :id` changes
  only labels and annotations.
- **Attach** requires the NIC's network to have `externalAccess`, the pool and
  network to be at the same site, and at most one floating IP per NIC. It
  advances the network's `generation`.
- **Wire.** `DesiredNetworkState.floatingIPs` carries `externalIP`, `logicalIP`,
  `vmId`, and `nicIndex`; the agent derives the port name. Floating IPs are sent
  to the agent that writes the VM's topology.
- **Agent.** `NetworkReconciler.plan` turns each attachment into a
  `dnat_and_snat` rule on the network's router, keyed by `(router, externalIP)`.
  The rule carries `logical_port` and an `external_mac` (`02:01:` plus the
  address), which makes the NAT distributed: the VM's own host handles the
  floating IP and answers ARP for it.
- **Reachability.** With static routes, point the pool at the uplink address;
  see [`deploy/frr`](https://github.com/samcat116/strato/tree/main/deploy/frr).
  At a BGP or peered site the hosts announce the addresses, as described below.
- There is no floating IP quota.

### Load balancers

A floating IP that leads to a load balancer is an address of the load balancer in
OVN, not a NAT rule.

With health checks on, a new backend gets no connections until OVN has checked it
once. OVN 26.03 would send it connections right away, and it checks only backends
that are in the load balancer's `vips`. So the agent first puts the backend on a
port of the load balancer's inside address that no listener uses, from 65535 down.
It looks for the result every second (every 5 seconds after the first 30) and then
moves the backend to the listeners, where OVN itself goes by the result. Until then
the backend's health is `unknown`, and the row's `strato-waiting-backends` names it.
Backends that already serve stay when health checks are turned on or a listener
changes.

A load balancer gets its health checks after it is attached to the router, and is
removed in one step. OVN answers ARP requests for the gateway's address with a MAC
address of its own while a load balancer has health checks but no router, and the
backends would lose their gateway.

Load-balancer convergence and backend health reports are accepted only from the
site's network controller, for networks in the scope that desired-state assembly
uses. Other reports are dropped, logged with the reporter and resource IDs, and
counted in `strato_load_balancer_unauthorized_observations_total`.

API mutations and observations take the same load-balancer row lock and re-read
before applying generation checks or changes. Listener and backend mutations lock
the parent first. Backend observations update only health fields and never revive
a deleted backend. A backend that targets a VM interface is deleted with that
interface.

## BGP and peered sites

OVN does not speak BGP. With `dynamic-routing` set on a logical router,
`ovn-northd` fills the `Advertised_Route` table and `ovn-controller` installs the
routes into a kernel table, which **FRR** on each host announces. This needs
OVN 26.03 or later (`dynamic-routing-vrf-id`), where the feature is still marked
experimental. With an older `ovn-northd` the networks with external access report
an error and nothing is announced.

### What each host of a routed site announces

Each host announces exactly the addresses that live on it: the floating IPs of
the VMs that run there, and for each project whose gateway is active there, its
uplink address and the floating IPs of its load balancers. When a VM or a gateway
moves, its addresses go with it.

- **Advertiser routers.** The site's network controller gives every host one OVN
  router, `adv-<chassis>`, tied to that host (`options:chassis`) and connected to
  the uplink switch. It has no address and carries no traffic. With
  `dynamic-routing-redistribute=lb,nat` and `-local-only=true`, OVN on that host
  writes the host's own addresses to kernel table 4200 as blackhole routes. They
  exist to be announced; traffic never uses that table.
- **Load balancers.** OVN also lists a load balancer's inside address in table
  4200, and FRR's filter keeps it on the host.
- **A load balancer without healthy backends** stays announced from attach to
  detach, and connections to it time out.
- **A stopped VM** keeps its port, so its host goes on announcing its floating IP
  until the host restarts. Packets to it are dropped.
- **FRR** announces table 4200 and filters it.
- **Joining and leaving.** The control plane sends the OVN name of each host of
  the site. A host that is only down stays in the list and keeps its router. A
  site that becomes a LAN, or has no project with external access, has no
  advertisers.
- **Stopping `ovn-controller`.** A normal stop takes the host out of OVN and
  clears table 4200, so its addresses are withdrawn until it starts again. After
  `ovn-appctl exit --restart` or a crash the routes stay.

The agent works around two bugs in OVN 26.03.0:

- `ovn-northd` looks up a floating IP's port only when it computes the announced
  routes, and a port created later does not trigger a recompute. Such a floating
  IP would be announced by all hosts. The host that creates a port therefore
  updates `strato-announced-ports` on the first advertiser router, and the
  network controller checks the same value on every pass. While a floating IP's
  VM has no port at all, all hosts announce the address and packets to it are
  dropped.
- `ovn-controller` computes an advertiser router's routes when the router's own
  port changes, but the router only counts once the host has claimed the switch's
  port too. The agent therefore creates the switch's port first and replaces both
  when the switch's port is missing.

### Announcing private subnets at a BGP site

A BGP site can announce a network's private subnets, so that outside clients
reach its VMs at their private addresses without a static route. It is off by
default and set per network with `PUT /api/networks/{id}/announcement`. Security
groups apply as usual.

**Who may turn it on.** Everything outside a site shares one routing table, so
announcing a range takes it away from every other project there. The permission
is its own, `network:announce`, and it is needed on the network and on its site.
No built-in role has it, so a policy has to name it. A project's admins cannot
grant it to themselves, because the site is not theirs.

**What is refused.** The network needs external access, and the site needs a
range of uplink addresses. Only private ranges can be announced (RFC 1918,
`100.64.0.0/10`, and `fc00::/7`). The subnet may not overlap another announced
network at the site, or the site's floating IP pools, uplink ranges, and gateway
subnets. While a network is announced, its subnets and external access cannot
change, and neither can the site in a way that breaks these rules. Every agent of
the site needs the `network/bgp-site-v1` capability.

**How it works.**

- **A table per project.** The project's router gets `dynamic-routing-vrf-id`
  with a number from 10001 to 14000 that no other project at the site has. Only
  the ports of its announced networks get
  `dynamic-routing-redistribute=connected`. OVN writes those subnets to that
  kernel table on the project's active gateway host only.
- **FRR** on every host announces all of these tables. The outbound filter names
  each announced subnet exactly.
- **The way in.** Every host has a route for the subnet to the project's router
  on `br-ex`, with the metric `4261412864`, which FRR reads as distance 254. Only
  the active gateway host can use it; on the others the route learned over BGP
  wins.
- **Address translation.** Replies to a connection from outside keep the VM's
  private address. A connection that a VM opens still leaves with the project's
  outside address.
- **Floating IPs** on an announced network are translated on the project's
  gateway host, not the VM's own. Their traffic takes one more hop, and their
  connections are interrupted when the setting changes.
- **The host's firewall** lets packets with a private source address leave OVN
  only if they are replies.

**A host that uses the range itself.** If a host has an address, a next hop, or a
more specific route inside an announced subnet, routing it to OVN could cut the
host off. That host leaves the network out and logs a warning. If it is also the
project's gateway host, the network cannot be reached until the gateway moves.
Docker's default `172.17.0.0/16` counts as such a range on a host that runs
Docker.

The announcement has a type, and `routes` is the only one.

### FRR's config at a BGP site

At a BGP site the agent on every host writes FRR's config. The site gives the AS
number and the address pools; `[host_uplink]` in the agent's config gives the
host's loopback and its upstream links.

- **Setting it up.**
  [`deploy/frr`](https://github.com/samcat116/strato/tree/main/deploy/frr) has the
  steps and an example config for the routers. In short: give every host its
  loopback and links in `[host_uplink]`
  and give the site a range of uplink addresses. Then choose "Routed over BGP" in
  the site's Uplink dialog. The AS number is the hosts' own and the same on every
  host; the upstream routers need another. The IPv4 gateway is an address in the
  floating IP range, which every host answers for. The control plane refuses the
  type while a host's agent lacks `network/bgp-site-v1`. A host without links
  reports why its uplink does not work, and the dialog shows that.
- **Sessions.** Each link gets an unnumbered BGP session, or one to the
  neighbor's address when the link names one. Every session has BFD and timers of
  3 and 9 seconds. Equal-length paths are used together. A session to an IPv4 or
  IPv6 address carries only that family.
- **Announcements.** The host announces its loopback, the routes in kernel
  table 4200, and those in the tables of projects with
  [announced networks](#announcing-private-subnets-at-a-bgp-site). The outbound
  filter passes only the host's own loopback, single addresses (`/32` and `/128`)
  from the site's pools, and the announced subnets, and only routes that start on
  this host.
- **Loading.** The agent checks a new config with `vtysh -C`, loads it with
  `frr-reload.py`, and only then saves it as `/etc/frr/frr.conf`. If it fails to
  load, the agent restores the saved one and waits 10 minutes before trying the
  same config again. The agent does not roll back a config that loads and then
  does not connect, such as one with an AS number the upstream router refuses.
- **Ownership.** The agent replaces the file that FRR's packages install, and
  never a config that someone else wrote. `manage = false` under `[frr]` keeps
  the agent away from FRR; see
  [`deploy/frr`](https://github.com/samcat116/strato/tree/main/deploy/frr). When
  a site stops being a BGP site, the agent leaves FRR as it is.
- **First config.** A host with only routed links reaches the control plane
  through FRR. The installer runs `strato-agent setup-frr`, which writes a config
  from `[host_uplink]` and an AS number. It announces only the loopback, and a
  comment marks it as the first config: `setup-frr` may replace that one, but not
  one with the site's pools. See
  [hosts with only routed links](../deployment/agents.md#hosts-with-only-routed-links).
- **systemd-networkd** deletes routes, next hops, and rules it did not make when
  it starts. Before the agent first loads a config, it writes a networkd setting
  that turns this off, and never changes that file again.
- **Health.** At a BGP site a stopped FRR, a failed config, or no session at all
  is unhealthy, and one session of several being down is degraded. At other sites
  a stopped FRR is reported but healthy. The site's uplink settings show a
  warning for each host whose FRR needs attention.
- **Requirements.** FRR 10.0 or later (for `redistribute table-direct`), with
  `bgpd` and `bfdd` on in `/etc/frr/daemons`. The installer does that.

#### Measured outages at a BGP site

Measured on 2026-12-28 with two hosts, each with two links to one FRR router. The
hosts and the router were VMs on one machine, so there were no real cards, cables,
or switches. Every session had BFD, which gives a link up after 0.9 seconds.

| Event | Without traffic for |
| --- | --- |
| One of a host's two links is pulled | up to 0.2 s |
| One of a host's two links loses packets but stays up | up to 0.9 s |
| Power cut of the gateway host, for VMs on the other host | 2.5 to 3 s |
| Orderly reboot of the gateway host, for VMs on the other host | 0.4 s |
| The gateway host loses all its links and keeps its tunnels | 1.8 to 3.7 s |
| The network controller's host loses all its links | none on the other host |
| Live migration of a VM with a floating IP | 0.5 s, or up to 0.8 s to the gateway host |
| The gateway is moved through the API | under 0.35 s |
| The router's FRR restarts | 3 to 5 s, for everything |

- A host with only routed links came back from a reboot without help. It answered
  after 16 seconds, and its VM after 39.
- After a floating IP is detached, its route is gone from the router within a
  second.
- Large packets work on every path. Where a packet crosses a tunnel, the sender is
  told the smaller MTU (1442 bytes with 1500-byte links).
- Single TCP connections reached about 29 Gbit/s between a VM and the router on one
  host's path, and 2.6 Gbit/s through a gateway on the other host. These numbers
  only show that the kernel path works; real cards will differ.

`frr-reload.py` undoes every line the config file does not have, including lines
FRR adds by itself. Compare a change to the generated config with
`show running-config` on a real FRR.

### Peered sites

At a peered site the router in front of the hosts knows nothing about BGP. It has
one static route per address pool, to an address that the hosts share. The host
that holds the address passes each packet on to the host it is for.

- **Setting it up.** In the site's Uplink dialog, choose "Routed between hosts".
  The IPv4 gateway is an address in the floating IP range, which every host
  answers for. The shared address is a free one on the hosts' own network. After
  saving, the dialog shows the static routes for the router, and the API returns
  them as `staticRoutes`. With IPv6 there is a second gateway and a second shared
  address.
- **One subnet.** All hosts need an address in the shared address's subnet.
  Agents report their hosts' addresses in each heartbeat. The control plane
  refuses the settings with the names of the hosts that don't fit, and warns
  about one that joins or moves later; that host takes no part. With IPv6, both
  addresses must be on the same card of each host; a host where they are not
  takes part with IPv4 only.
- **Capability.** The control plane refuses the type while a host's agent lacks
  `network/peered-site-v1`, and does not let such a host join through the API.
  One that enrolls into the site is named in a warning and is never a gateway
  host.
- **Routes between hosts.** The hosts have BGP sessions with each other over
  IPv4, for both families, in AS 64512, which never leaves the site. The two
  hosts that joined first are route reflectors. Up to 8 hosts, every pair has a
  session as well. FRR announces single addresses from the pools that live on
  this host, out of kernel table 4200.
- **Password.** The control plane makes one per site, stores it encrypted, and
  sends it to the site's agents. BGP signs each packet with it (TCP MD5). It
  changes when a site stops being peered and becomes peered again. It is in
  `/etc/frr/frr.conf`, which only root and the `frr` user can read.
- **The shared address.** FRR's `vrrpd` decides who holds it. The VRRP group is
  the last part of the IPv4 address, so no other VRRP user on that network may
  have the same group. Each host has the address on its own devices,
  `strato-vip4` and `strato-vip6`, with the MAC that VRRP prescribes; FRR turns
  them on only on the holder. The agent also stops the card from answering ARP
  for addresses that are not on it. The IPv4 and IPv6 holders can differ. VRRP
  has no password, so anyone on the hosts' network can take the address.
- **AppArmor.** Ubuntu 26.04's profile for `vrrpd` does not allow raw sockets,
  which VRRP needs. Before the agent loads a config with VRRP, it adds
  `capability net_raw,` to `/etc/apparmor.d/local/vrrpd` and reloads the profile,
  once per agent start, then turns the VRRP group off and on once. A group that
  does not start makes FRR degraded, or unhealthy when the host has no session
  either.
- **VRRP priorities.** Every host has its own, by the order of their addresses.
- **When a host fails.** Another takes the shared address after 1.5 to 2
  seconds. A host that restarts leaves it there. One that only lost its network
  may take it back, which costs about 2 seconds more.
- **Limit.** All traffic from outside goes through the holder's card. Traffic to
  the outside leaves each host directly.

`show vrrp` and `show bgp summary` in `vtysh` show which host holds the address
and whether the sessions are up. `vrrpd` must be on in `/etc/frr/daemons`; the
installer does that.

## Known limitations

- **Controller failover is manual** (`PUT /api/sites/:id`).
- **Floating IPs, their pools, and load balancers are IPv4-only.**
- **[NAT64](#nat64) is opt-in.** Moving a gateway resets translated connections.
- **IPv6 egress uses NAT66** over the network's ULA prefix.
- **OVN stops sending router advertisements** when a router's NAT rules or load
  balancers change. `ovn-northd` 26.03.0 to 26.03.3 and 26.09.0 then drop the
  `ipv6_ra_*` options of the router's ports from the southbound database. On
  every pass the network controller compares the southbound `Port_Binding` rows
  with the router ports that should advertise, and if the options are missing it
  changes `strato-ra-refresh` in one port's `external_ids`, which makes
  `ovn-northd` write them again. A gap lasts five minutes at most. The upstream
  fix (`476ddc10a`) is expected in 26.03.4 and 26.09.1.
- **A chassis whose metadata namespace failed to converge** gives guests a route
  to an address nothing answers, which shows up as a hung probe.

::: info Validation status
- The metadata service, the link-local allow for a NIC in a rule-less security
  group, and the per-instance kill switch are verified on one hypervisor (Ubuntu
  24.04 guest, Ubuntu 26.04 host, OVN 26.03). Several chassis serving one
  network, and a host reboot, are untested.
- The generated `network-config` is verified through cloud-init's five renderers
  (`netplan`, `eni`, `network-manager`, `sysconfig`, `networkd`). Boot tests on
  Debian 13, Fedora, and Rocky are outstanding.
- Floating IPs with static routes are verified on one host.
- BGP sites are verified in a lab of virtual machines with two hosts and one FRR
  router, for IPv4 and IPv6 ([results](#measured-outages-at-a-bgp-site)). Real
  cards, switches, and routers of other makers are untested.
:::

## Not built

- **Managed underlay.** Strato does not provision a mesh VPN between hosts or
  sites.
- **Inter-site L3.** The intended design is BGP between site gateways over the
  underlay, with each site an independent OVN deployment, not OVN-IC. Stretched
  L2 across sites is not planned.
- **Control-plane-hosted ingress.** Edge nodes that give a VM a public endpoint
  or address over a dial-out tunnel, reusing the floating IP NAT path.
- **Sandbox DNS registration.** Sandboxes get no derived DNS records; see
  [DNS](./dns.md).

## References

- Agent OVN driver: `agent/Sources/StratoAgentRuntime/NetworkServiceLinux.swift`
  and its extensions
- Planning: `agent/Sources/StratoAgentCore/NetworkReconciler.swift`,
  `SecurityGroupReconciler.swift`, `NetworkACLReconciler.swift`,
  `HostUplinkPlan.swift`, `GatewayChassisPlan.swift`, `FRRConfig.swift`
- Chassis bootstrap: `agent/Sources/StratoAgentCore/OVNChassisBootstrap.swift`
- Network orchestration: `agent/Sources/StratoAgentRuntime/NetworkOrchestrator.swift`
- Control-plane models: `control-plane/Sources/App/Models/LogicalNetwork.swift`,
  `VMNetworkInterface.swift`, `Site.swift`, `FloatingIP.swift`
- Authority: `control-plane/Sources/App/Services/SiteNetworkAuthority.swift`
- IPAM: `control-plane/Sources/App/Services/IPAMService.swift`
- Wire types: `shared/Sources/StratoShared/VMSpec.swift` (`NetworkSpec`),
  `ReconciliationProtocol.swift`
- [OVN dynamic routing](https://docs.ovn.org/en/latest/topics/dynamic-routing/architecture.html)
