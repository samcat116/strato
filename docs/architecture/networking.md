# Networking Architecture &amp; Roadmap

> **Status:** Design / roadmap document. Describes the current state of Strato
> networking (L3 and multi-node are implemented) and the intended evolution
> toward multi-site connectivity. Sections marked _(future)_ are not yet
> implemented.

Strato's networking is built on **OVN/OVS** on Linux (via
[SwiftOVN](https://github.com/samcat116/swift-ovn)) and native
Virtualization.framework NAT on macOS (dev/test only). The control plane owns
**IPAM** and network CRUD; agents translate desired state into the OVN/OVS data plane on each hypervisor.

Apple NAT interfaces retain a logical-network reference for project/site
placement and a unique managed MAC, but receive addresses from host DHCP.
Creation does not reserve IPv4/IPv6 from logical-network IPAM, attach security
groups, or register hostnames in managed DNS. Explicit security groups are
rejected because NAT cannot enforce them. New Apple NICs report empty managed
address and security-group lists; existing Apple address rows are excluded from DNS
assembly and hostname reservations.

This document covers where we are, the target deployment topology (a SaaS
control plane orchestrating customer-run sites), the layered model we are
building toward, and a phased roadmap.

## Current state (as of this writing)

Most of the layered model below is implemented. What exists today:

- **First-class networks.** Every `LogicalNetwork` belongs to exactly one
  project (issue #765) — names are unique only within their project, IPAM
  (`IPAMService`) allocates per network id — and networks ride the periodic
  sync as `DesiredNetworkState` entries, so topology is level-triggered from
  desired state rather than a side effect of VM placement (§Phase 1).
- **L3 within a site.** Per-project logical routers, cross-switch east-west,
  and SNAT egress through an operator-configured uplink (§Phase 1).
- **Multi-node sites.** A shared per-site OVN central
  (`deploy/ovn-central/`) with a CP-designated network-controller agent as
  the single topology writer; one logical network spans a site's nodes over
  geneve (§Phase 2).
- **Floating IPs**, realized as distributed `dnat_and_snat`, and announced over
  BGP at a BGP site (§OVN dynamic routing).
- **Security groups** as OVN ACLs on port groups, with a site-wide
  default-drop group (§Security groups).
- **Network ACLs** as optional, ordered stateless ACLs on tenant logical
  switches, composed with security groups through OVN tiers (§Network ACLs).
- **IPv4/IPv6 dual-stack**: a generated ULA /64 alongside each network's v4
  subnet by default, per-family NIC address rows, RA + DHCPv6 delivery.
- **Fleet-wide MAC allocation.** VM and sandbox NICs draw locally administered
  unicast addresses from `MACAllocator`; a shared database ledger makes the
  canonical MAC unique across both interface tables, while per-table unique
  constraints provide an additional backstop.
- **Instance metadata (IMDS)**: guests read their own metadata over HTTP at
  `169.254.169.254` / `[fd00:ec2::254]` behind a mandatory IMDSv2-style token
  handshake (STR-56). The document rides the sync (wire v26). QEMU guests use
  the OVN localport + per-chassis namespace transport (wire v27); Firecracker
  VMs use a v2 MMDS snapshot configured per opted-in NIC and refreshed by the
  agent on each sync (STR-67). Guests are told how to reach the addresses
  (STR-53), and security groups can't take that reachability away (STR-54)
  while an operator still can, one VM at a time (`VM.metadataEnabled`,
  STR-185) — see §Instance metadata (IMDS).

What genuinely remains missing (details in §Known gaps):

- **Networked-sandbox snapshots** (STR-104): a checkpoint carries no
  Firecracker network device to remap, so restore and fork refuse a sandbox
  that has a NIC. Everything else in sandbox networking is landed — the jail
  attach (STR-100), the guest's own configuration (STR-101), security groups
  (STR-102) and the per-agent capability gate that put the NIC on the wire
  (STR-103).
- **CP-hosted ingress** (§Phase 4) and **inter-site L3** (§Phase 5) are
  unbuilt.
- **DNS**: realized in the datapath. The OVN `DNS` table answers A/AAAA/PTR
  (STR-39), and each network's link-local CoreDNS answers the full record
  vocabulary and forwards the rest through the hypervisor's egress (STR-40).
  Inbound resolution from outside the overlay and external publication are still
  open. See [dns](./dns.md).

## Configure a network from the CLI

Use `strato network create` to place a project network at a site. New networks
default to dual stack with a generated IPv6 /64. Supply `--subnet6` for an
explicit prefix, optionally with `--gateway6`. Use `--no-ipv6` for IPv4 only.

```bash
strato network create private --project "$project" --site "$site" \
  --subnet 10.2.0.0/24 --subnet6 fd42:1::/64 --no-external-access
strato network update "$network" --dhcp --lease-time 3600
strato network get "$network"
```

The lease time is in seconds. `--external-access` allows guests to use the
site uplink, and `--no-external-access` disables that access. Detach floating
IPs before disabling external access. Use `--name`, `--subnet` and `--gateway`
on update to change the network name or IPv4 addressing.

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

## Load-balancer observations

Load-balancer convergence and backend health reports are accepted only from the
site's designated network controller, for networks in the same authoritative
scope used by desired-state assembly. Non-authoritative reports are dropped,
logged with the reporter and resource IDs, and counted by
`strato_load_balancer_unauthorized_observations_total`.

API mutations and observations take the same load-balancer row lock and re-read
before applying generation checks or changes. Listener/backend mutations lock
the parent first; backend observations update only health fields, preserving
concurrent configuration changes and never reviving deleted backends.
A backend that targets a VM interface is deleted with that interface, so
deleting a VM or detaching the interface takes it out of every load balancer.

## CIDR admission

Network create and update serialize sibling subnet checks and writes in one
transaction under the project's network-mutation admission lock, before row,
quota, resolver, and DNS locks. Load-balancer deletion also takes project
admission before its row/cascade locks and network generation write, preventing
a cycle with network updates during its later quota release. IPv4 and IPv6 are checked independently within
the project; legacy project-less rows retain their existing overlap behavior.

External pool create and site moves check and save under a transaction-scoped
`floating_ip_site_admission` lock for the destination site. Updates reload the
pool under a row lock after admission. This namespace is separate from the
per-pool `floating_ip_pool` address-allocation lock; admission in one project or
site does not block an unrelated scope. Pool creation remains IPv4-only.

## Fabric convergence observations

The agent reports the outcome of fabric reconciliation through
`ObservedStateReport.networks`, `.securityGroups`, and `.portMemberships`
(STR-294, wire v61). These observations describe whether the agent's own
realization work succeeded; they do not verify packet delivery. A successful
pass advances the observed generation, while an error identifies the failed
generation and its retry classification. Logical-network and security-group
API responses expose the resulting `conditions`.

Only the site's designated topology authority reports network and
security-group results. Other agents send nil for those fields, which means
they have no opinion. The control plane checks the reporting authority before
persisting results. Network outcomes include failures in the authority's
topology, ACL, DHCP, and DNS reconciliation. DNS write failures
are attributed to the affected networks, including a network being detached
from a zone; DNS zones do not have a separate observed-state row.

A security group can be required in several sites. The control plane keeps
one `SecurityGroupSiteObservation` per required site, derived from VM and
sandbox NIC attachments and transitive remote-group rule references. Its
aggregate observed generation is the minimum across that set. All required
sites must acknowledge the current generation before the group converges;
one site's success cannot clear another site's failure. Removing the last
attachment removes the obsolete site requirement. An unused group has no
authority work and receives no convergence deadline.

Port membership is reported by every workload host, independently of topology
authority. Each result identifies the interface and desired security-group
set, including failures to add default-deny membership. The control plane
checks workload placement and the current attachment set under the membership
lock before storing the NIC's status and error.

Network mutations and required security-group work receive a convergence
deadline. Mutations renew it without shortening an existing longer deadline.
The stuck-convergence sweep degrades work that receives no current
acknowledgement before its deadline. An explicit failure already degrades the
resource; a blocked failure also retains its deadline while the dependency is
retried. A delayed report for an older generation cannot erase a current
failure, and only current-generation success clears that failure. Agents
continue reconciling level-triggered desired state so a later successful pass
can recover without another mutation.

Per-host resolver/metadata failures, agent failure metrics, and asynchronous
mutation receipts remain outside this observation slice. Local typed errors
retain their failure classification, but SwiftOVN currently flattens OVSDB
server errors into `OVNManagerError.operationFailed(String)`. Those failures
are conservatively transient: distinguishing permanent server-side validation
errors requires preserving the structured error upstream, not parsing prose.

## Target deployment topology

The product shape is a **SaaS control plane** orchestrating **customer-run
sites**. A **site** (a.k.a. availability zone) is a group of the customer's
hypervisors that share — or can be made to share — a routable underlay.

```
                    ┌─────────────────────────────┐
                    │   SaaS Control Plane          │
                    │   (orchestration + IPAM +     │
                    │    ingress edge, §Layer 2)    │
                    └───────────┬─────────────────┘
                        WSS (agent dials out)
              ┌─────────────────┼─────────────────┐
              │                 │                 │
        ┌─────┴─────┐     ┌─────┴─────┐     ┌─────┴─────┐
        │  Site A   │     │  Site B   │     │  Site C   │
        │ (OVN dep) │◄───►│ (OVN dep) │◄───►│ (OVN dep) │
        └───────────┘ BGP └───────────┘ BGP └───────────┘
          east-west via direct site-to-site tunnels (§Layer 0)
```

Two planes, deliberately separate:

- **Control plane (CP ↔ agent):** the existing WebSocket. The agent dials
  _out_ over WSS, so it works behind NAT with no inbound config. Orchestration
  **does not** ride the data-plane VPN.
- **Data plane (hypervisor ↔ hypervisor):** OVN geneve tunnels, which require
  chassis encap IPs to be mutually routable — provided by the underlay
  (§Layer 0).

### Division of responsibility

- **Control plane owns:** IPAM, network/router/floating-IP _desired state_, and
  pushing it to sites over the WebSocket. It is an orchestrator, **not** an OVN
  participant.
- **Each site owns its own OVN deployment** (one NB/SB/northd per site) — the
  site is the OVN blast radius. This preserves fault isolation between sites and
  between tenants, and keeps the southbound DB off the WAN.
- **Agents own** the local data plane: TAP creation, `iface-id` port binding
  (always local to the chassis, even when the NB is shared), and chassis
  bootstrap.

IPAM's allocation is what the control plane *assigned* a NIC (`vm_interface_addresses`).
What the guest actually *configured* — DHCP leases, IPv6 SLAAC, manual changes —
is only visible through the QEMU guest agent, reported per-MAC and persisted
separately (`vm_interface_observed_addresses`) so the API and UI can show
observed alongside allocated (issue #563). See
[agent](./agent.md#qemu-guest-agent-qga).

The NIC's MAC comes from `MACAllocator`, not from the agent or a vendor OUI.
It uses the locally administered `02:` prefix plus 40 random bits, canonicalized
as six lowercase colon-separated octets by `MACAddress`. Randomness supplies a
candidate, not the uniqueness guarantee: allocation inserts it into
`mac_address_allocations`, whose primary key spans VM and sandbox interfaces,
and redraws on conflict. Each interface table also has a unique `mac_address`
constraint. Deleting an interface releases its ledger row through a database
trigger, including when its owning workload is cascade-deleted. Existing MACs
are never renumbered during upgrade; the ledger migration backfills them and
refuses to install over a collision while naming every affected interface. A
startup audit repeats that diagnosis and records the duplicate-group gauge so
a damaged or incorrectly recorded schema cannot make a collision silent.

## The layered model

We build connectivity as four independent layers. Keeping them separate is what
lets a datacenter site and a NAT'd/scattered site use different underlays while
sharing everything above.

### Layer 0 — Underlay (chassis reachability)

OVN needs chassis encap IPs to be mutually routable; it does **not** build this
itself. Options, pluggable per site:

- **LAN / customer-provided routing** — nodes already on one routed network.
  Nothing for Strato to do.
- **Mesh VPN (WireGuard)** — for nodes behind NAT or across the WAN. A managed
  mesh (Tailscale / Netbird / Netmaker style) gives NAT traversal, key
  rotation, and roaming; rolling raw WireGuard means owning peer discovery and
  NAT hole-punching ourselves.
- **BGP-routed / EVPN fabric** _(datacenter sites)_ — leaf-spine L3 fabric with
  ECMP and BGP/BFD failover. OVN rides on top unchanged; full EVPN Type-2/-5 is
  only warranted when the fabric must carry L2/VTEP state for non-OVN endpoints.

Contract each driver must satisfy: **chassis encap IPs are mutually routable.**
Every chassis in a site therefore needs an encap IP of the same family. The agent
detects one from the default route, IPv4 first and then IPv6, so in a site that
mixes dual-stack and IPv6-only hosts set `ovn_encap_ip` to the IPv6 address on
the dual-stack ones.

**Topology guidance:** within a site, LAN or a local mesh. Between sites, use
**direct site-to-site tunnels** for east-west — do _not_ hairpin east-west
through the SaaS (latency + SaaS bandwidth cost). A spoke to the SaaS edge
exists only for CP-hosted ingress (§Layer 2).

**MTU is a footgun:** WireGuard (~60–80 B) under geneve (~38–58 B) stacks two
encapsulations. On a 1500 underlay the VM MTU must drop well below 1400, or run
jumbo frames on the underlay where we control it. If WireGuard already
encrypts, do **not** also enable OVN IPsec (double crypto).

_(future)_ **Strato-owned multi-site underlay config.** Long-term, Strato
should own and provision the underlay config across a customer's sites (managed
WireGuard mesh) rather than assuming customer-provided routability. Deferred —
not in the near-term roadmap.

### Layer 1 — Tenant overlay (OVN)

OVN geneve logical switches + **logical routers** + **SNAT**, identical across
all site types. This is where the L3 gap closes:

- A logical router per network (or per project) provides a real gateway.
- **SNAT** to the site uplink gives VMs outbound connectivity.
- Multiple switches connected to one router provide east-west routing within a
  site.

Keep OVN's **geneve** overlay — do not replace it with EVPN-VXLAN. OVN uses
geneve specifically to carry its logical metadata (datapath + ingress/egress
port); VXLAN cannot, and OVN restricts VXLAN to limited hardware-VTEP
integration. EVPN belongs in the underlay/edge, not the tenant overlay.

#### Link-local services — the localport

A logical switch publishes its **link-local service addresses** via an OVN
logical switch port of type **`localport`**. A localport is the primitive
designed for exactly this: `ovn-controller` instantiates it on every chassis and
never forwards it across geneve tunnels, so one address can be published
site-wide and every guest still reaches its own host. OpenStack's neutron
metadata agent and ovn-kubernetes' management port both use it. OVN answers
guest ARP and Neighbor Solicitation from the port's `addresses` field, which is
why the addresses need not belong to the switch's subnets.

Two services ride localports, each with its own per-network opt-out — and they
get **a port each**, because they terminate in different namespaces and a
localport attaches to exactly one:

- **Instance metadata** (`metadataEnabled`, STR-49) on `169.254.169.254` and
  `fd00:ec2::254`, the two cloud-init's Ec2 datasource already probes,
  terminated in the network's chassis namespace.
- **The network's DNS resolver** (`resolverEnabled`, STR-40) on a per-network
  pair derived from an allocated index — `169.254.<hi>.<lo>` and
  `fd00:ec2:1::<index>` — terminated in the **host** namespace, because a
  resolver has to forward and a chassis namespace has no egress. See
  [dns](./dns.md) §Where it runs and
  [ADR 0008](../adr/0008-resolver-in-host-namespace.md).

The two ports share a teardown set, but each is protected from teardown by *its
own* service's silence, so a sync with no opinion about one does not reap the
other's port. Within a port, `addresses` carries one `"<mac> <ip>…"` entry whose
address order is fixed (v4 then v6) because the drift check compares that one
joined string.

The metadata port's name keeps its historical `-metadata` suffix, and its OVS
interface the `strato-role=metadata` marker. Renaming either would orphan the
rows every live site already has, which is a fleet-wide localport outage bought
for a cosmetic gain. The resolver's port is `lsp-<uuid>-resolver` with
`strato-role=resolver`, new in STR-40 and free to be named plainly.
`external_ids:strato-resolver-addresses` records which addresses its interface
was built for, so a re-indexed network re-realizes.
The mark alone doesn't say that the interface still works, because it is on disk
and the interface's addresses are not: see [dns](./dns.md) §Where it runs.
`external_ids:strato-services` records which services a namespace
was actually built for, so turning a resolver on re-realizes exactly the
namespaces that need it rather than all of them or none.

For QEMU on OVN, the localport is the *transport* half of the IMDS story;
Firecracker uses its VMM-local MMDS transport instead. Because Firecracker's
per-NIC MMDS allow-list is pre-boot configuration, changing that policy
replaces the VMM process and restores the VM's desired power state. The
*payload* half is the per-VM metadata document itself: the control plane builds
it (the factory extension in `InstanceMetadataFactory.swift`) and
`DesiredStateAssembler` attaches it to each VM's
`DesiredVMState.metadata` (wire v26, STR-48/51;
`shared/Sources/StratoShared/InstanceMetadata.swift`). The agent keeps it in
`MetadataStore` (STR-52), written by the reconciler as syncs arrive and read
with no control-plane round trip, so it holds per VM exactly what the metadata
listener serves — see [agent](./agent.md) §Instance metadata store.

`PATCH /api/vms/:id` replaces a VM's tags and/or SSH authorized-key list
(STR-66). The values and the VM generation advance in one transaction, then the
control plane rings that VM's placed agent through the cross-replica desired-state
doorbell. The next sync therefore updates `MetadataStore` without recreating or
rebooting the VM, and an older delayed sync cannot overwrite the rotation.

That guarantee ends at the metadata boundary. **cloud-init does not re-read and
apply a rotated key inside an already-running guest.** An IMDS-backed VM sees
the new document on its next datasource run — after a reboot, or an explicit
`cloud-init clean` and re-run. A legacy `metadataSource: iso` VM keeps using the
immutable payload on its seed ISO; the PATCH still updates its durable and IMDS
metadata, but it cannot rotate the seed. Applying rotations live is the VM guest
agent's job, not the IMDS's.

The **listener** joining the two is STR-56: one child process per namespace,
started by the agent through `ip netns exec`, answering on both addresses
behind a mandatory IMDSv2-style token handshake and identifying its caller by
source address within the namespace's network. Responses carry a hop limit of
1, so a guest cannot relay them off-box. See [agent](./agent.md) §Instance
metadata server and [ADR 0006](../adr/0006-imds-session-auth.md).

**Whether a given VM is served at all is `VM.metadataEnabled`** (STR-185, wire
v39), which travels as `InstanceMetadata.serviceEnabled`. The listener resolves
the caller first and refuses it a step later, rather than the control plane
dropping the instance from the servable set: an unserved instance still has to
be *indexed*, or its addresses stop resolving `.ambiguous` on a collision and
start resolving to the neighbour whose identity it was hardened away from.
Absence of the field means enabled — a control plane that predates the switch
opted nobody out — and the version gate therefore points the other way, at the
agent (§The per-instance kill switch, below).

The localport realization itself has **two halves with two different owners**,
and that shape is load-bearing rather than incidental:

- The **localport itself** is one row in the shared northbound database, so it
  is authored only by the site's network controller, from
  `DesiredNetworkState.metadataEnabled` / `.resolverEnabled`. It rides the
  network desired state rather than the per-VM spec for `dhcpEnabled`'s reason:
  network-level edits don't bump VM generations, so a converged VM would never
  re-realize it.
- The **chassis-local termination** — an OVS internal port on `br-int` carrying
  `external_ids:iface-id=<lsp>`, moved into a namespace and given the enabled
  services' addresses — must exist on *every* host running a NIC on that
  network, including the sited agents that receive an empty `networks` list
  because they may not author topology. Its input is therefore the agent's own
  workload specs (`NetworkSpec.metadataEnabled` / `.resolverEnabled`), and it
  converges before the reconciler's authority guard. Its teardown trigger is
  different too: the last local NIC leaving the network, not the network being
  deleted.

The **resolver has the same two halves with the same two owners** — its own
localport authored by the site controller, its own OVS internal port realized on
every host with a local NIC — but the second half stays in the **host**
namespace, with a per-network routing table and an `ip rule` matching its source
address so replies leave the right port. Its **CoreDNS is a third piece with the
second one's ownership**: a *single* host-wide process binding one server block
per network address pair, converged immediately after the ports and likewise
ahead of the authority guard. Guests may push at most `[resolver] rate_limit_pps`
packets per second at either interface — 1024 by default, AWS's ceiling for its
link-local services — policed on ingress with `tc`, because what it protects is
the hypervisor rather than either service.

Because that foot is in the host namespace it is fenced explicitly: forwarding
disabled for both families (for IPv6 with an `ip -6 rule` too, because the kernel
goes by the host-wide setting there), `rp_filter` set loose (strict would drop the guest
queries the policy-routed table has no return route for), `arp_ignore=1` /
`arp_announce=2` so the host does not answer ARP there for addresses on its
other interfaces, and `accept_ra=0` so a guest's Router Advertisements never
reach the host's routing table. The loose `rp_filter` needs
`net.ipv4.conf.all.rp_filter` to not be `1` — the kernel takes the max of the
two — which the agent's preflight reports rather than changing. See
[ADR 0008](../adr/0008-resolver-in-host-namespace.md).

**One namespace per network per chassis** (`strato-md-<network-uuid>`, mirroring
OpenStack's `ovnmeta-<network>`). Not an isolation nicety — overlapping tenant
subnets are supported by design, so two guests on different networks can both be
`10.0.0.5`. A listener in a shared namespace would see identical
`(source, destination, port)` for both and could not tell which instance was
asking, and "the source address identifies the caller" is the entire security
model of an instance metadata service. Reply routing breaks on the same
ambiguity. See [ADR 0003](../adr/0003-imds-chassis-namespace.md).

Source-IP identification is sound only because VM logical switch ports carry
`port_security`, pinning each to its allocated MAC and addresses — without it a
guest could spoof a neighbour's address and be served that instance's metadata.
Nothing in the metadata code references that dependency, so it is recorded in
the ADR rather than left implicit.

Convergence observes the namespace, not just the OVS interface row: the two have
different lifetimes (`conf.db` on disk, `/var/run/netns` on tmpfs), so after a
host reboot the row returns and `ovn-controller` answers ARP while nothing
terminates the address. Guests would hang rather than fail fast — worse than
having no metadata port at all.

The IPv6 address is added unconditionally, including on v4-only networks, so
both halves of the reconcile derive from one input with no drift. In practice a
guest can only *use* it on a dual-stack network: with no global IPv6 address it
has no valid source address for a ULA destination.

None of these addresses belongs to the switch's subnets, so each needs an
advertised route before a guest can reach it. Most Linux images carry a `169.254.0.0/16`
link-local route that covers the v4 address by accident, but that is not
universal and nothing covers the v6 ULA — so STR-53 advertises both explicitly,
through **two mechanisms with different reach**:

- **DHCP option 121** (`classless_static_route` on the network's OVN
  `DHCP_Options` row) carries the v4 routes to any DHCP client that asks for the
  option, whatever the guest OS and whether or not it read a cloud-init seed. A
  client that leaves 121 out of its parameter request list — an older
  `dhclient` without `rfc3442-classless-static-routes` in `request` — never
  sees it, which is exactly why `router` stays in the map beside it. The option
  also repeats the network's default route: RFC 3442 requires a client that
  *does* understand option 121 to ignore option 3 (`router`) outright, so
  advertising only the metadata route would trade the guest's default gateway
  for it.
- **The NoCloud `network-config`** (`CloudInitProvisioner.networkConfigYAML`)
  carries the v4 route for statically addressed NICs, and the **v6 route for
  every** NIC on a dual-stack network. There is no DHCPv6 counterpart to option
  121, and an RA cannot help either: RFC 4191 route information advertises a
  route *via the advertising router*, which has no path to a localport hanging
  off the switch. The seed is the only v6 delivery path there is.

Both are on-link routes with an explicit **zero next hop** (`0.0.0.0` / `::`):
the guest ARPs or NDs for the metadata address itself, which OVN's responder
answers from the localport's `addresses`. The zero next hop is written out
rather than the route being left gateway-less because cloud-init's `eni` and
`sysconfig` renderers — first and second in its renderer priority, so
Debian/ifupdown and RHEL-family images reach them before netplan and
NetworkManager — raise `KeyError` on a gateway-less v2 route and abort the
*entire* network render. The v6 route still no-ops on those two (they emit a
literal `via ::`, which iproute2 rejects); netplan/systemd-networkd and
NetworkManager install it.

Within the seed, one NIC per family carries the routes — the first that can
discharge that family — because two interfaces claiming the same destination is
a duplicate route the guest resolves arbitrarily. That is AWS's `eth0`-only
rule, generalized so a VM whose NIC 0 is on a metadata-disabled network (or is
v4-only while a later NIC is dual-stack) still gets the route.

**That is a property of the seed, not an invariant of the feature.** Option 121
is authored on the *network's* `DHCP_Options` row and delivered to every DHCP
client on that network, which the seed does not arbitrate: a VM with NICs on
two metadata-enabled DHCP networks receives the v4 route on both, and which one
survives is down to the order its DHCP client writes them. Harmless — either
route reaches a namespace serving that same VM — but the deduplication is not
what makes it so, and a per-network option row cannot do better.

Neither mechanism is retroactive for a *booted* guest: the seed is written at
provisioning time, so an existing VM picks up the v6 route only on rebuild,
and option 121 arrives with the next lease — within one `lease_time` (3600s by
default) of enabling the service on a network.

Reachability does not depend on the guest's security groups: the drop group
carries implicit, non-overridable egress allows to both metadata addresses
(STR-54) and to both resolver addresses (STR-40) — see §Security groups → The
implicit link-local allows.

**With the resolver enabled, the network's `dnsServers` change meaning.** The
DHCP `dns_server` option becomes the resolver's link-local address, and the
configured list becomes what that resolver forwards to. The field, its
validation and its wire shape are unchanged; only the consumer moves. A pre-v37
agent never sees `resolverEnabled` and keeps handing the list to guests
verbatim, so the redefinition is inert across skew in both directions.

### Layer 2 — Edge / north-south

Progression from simplest to most capable:

1. **SNAT egress** (Layer 1) — outbound only.
2. **Floating IPs** — OVN `dnat_and_snat` NAT on the router (external_ip =
   floating, logical_ip = VM fixed IP). With a distributed gateway port the NAT
   is handled on the hypervisor hosting the VM ("L3 to the host"). Reachability
   from outside: static routes first, BGP advertisement later.
3. **BGP advertisement of prefixes** (customer brings public IPs at their site)
   — see §OVN dynamic routing. Gives ECMP + fast failover + migration-follow
   for floating IPs.
4. **CP-hosted ingress ("public IP as a service")** — the SaaS owns the public
   IPs; see below.

#### CP-hosted ingress / "CDN"

To give an internal VM a routable public IP without the customer owning public
IP space or configuring inbound firewall rules, the SaaS runs edge nodes and
tunnels traffic in. Two tiers:

- **L7/L4 reverse-proxy ingress (build first).** SaaS edge terminates
  TCP/TLS/HTTP and proxies to the VM over a **dial-out** tunnel (the
  site/agent initiates the tunnel to the edge — zero inbound config at the
  customer). This is the Cloudflare-Tunnel / ngrok / inlets model, and it is
  where actual "CDN" behavior lives (TLS termination, HTTP caching, WAF, DDoS
  absorption). The VM gets a public _endpoint_, not a real IP.
- **L3 elastic public IP (heavier, later).** SaaS assigns a real public /32,
  announces it (BGP/anycast) from the edge, and tunnels all IP traffic for it to
  the VM. AWS-elastic-IP-style; all-protocol.

Both **reuse the floating-IP/NAT machinery** — the edge tunnels to the site
gateway and the site's OVN DNATs to the VM; the "external" side is the SaaS
tunnel instead of the customer's uplink. Go in with eyes open on **bandwidth
cost** (all ingress + return transits the edge; caching only helps HTTP) and
that **multi-PoP anycast is a genuine CDN build**, not a single-edge feature.

### Layer 3 — Inter-site connectivity

- **L3 routing between sites (default).** BGP between **site gateways** (not
  between every hypervisor), over the underlay. Each site stays an independent
  OVN deployment; gateways exchange each site's prefixes. We chose this over
  **OVN-IC**: IC adds per-tenant IC databases, gateway-chassis HA, IPsec, and
  replicating all policy anyway — for only route exchange, which BGP does more
  simply and with real policy control.
- **Stretched L2 across sites _(opt-in, discouraged)_.** Possible two ways:
  (a) one OVN deployment spanning both sites (sacrifices per-site isolation,
  puts SB over the WAN — avoid); (b) an EVPN Type-2 L2 bridge between separate
  deployments (the "real" DCI mechanism). Stretched L2 over a WAN is generally
  an anti-pattern (BUM flooding, coupled failure domains, latency). Default to
  L3; build L2 stretch only for a concrete same-tenant need (legacy same-subnet
  app, cross-site live migration).

## Ports of a VM that moves

A VM that live-migrates (STR-13) keeps its logical switch port. For the length
of the move the target agent sets two of the port's `options`:

- `requested-chassis=<source>,<target>`: both chassis may bind it, the source as
  the main one.
- `activation-strategy=rarp`: OVN drops traffic from and to the port on the
  target until it sees the RARP that QEMU sends when the guest starts there.

When the guest has arrived the port requests the target alone, and when the
migration closes both options are removed. An agent only clears them while the
list names its own chassis, so a late cleanup cannot disturb the next move.
Releasing the VM on the source removes its TAP device and OVS port, never the
logical port.

On a switch with a localnet port, OVN tunnels all traffic of a port that requests
several chassis. The tunnel network's MTU therefore has to be large enough for
the encapsulated frames, or large packets are lost during the move.

## Sandbox NICs

A VM's VMM runs in the host network namespace, so its NIC is a host TAP plugged
straight into `br-int`. A jailed sandbox's Firecracker does not: it runs
chrooted inside `strato-sbx-<id>`, as a per-sandbox uid, with `CAP_NET_ADMIN`
dropped, and its only network backend is a TAP opened *by name from inside the
jail* — no fd passing, no vhost-user. So the device has to exist in that
namespace, owned by that uid.

The path is `NetworkServiceLinux`, driven through the same `NetworkOrchestrator`
the VM path uses — not a special case inside the sandbox runtime — selected by a
`NICPlacement` the agent derives from the jail plan (STR-100; the jail itself —
chroot, per-sandbox uid, netns lifecycle — is described in
[sandboxes.md](./sandboxes.md#jailer-hardening)).

**Port namespace.** Sandbox ports are `sbx-<id>[-<n>]`, deliberately disjoint
from the VM path's `vm-<id>[-<n>]`, so the two kinds are distinguishable in OVN
and OVS. Everything else about the logical port — switch lookup, DHCP options,
addressing, `port_security` — is the VM path unchanged.

**Topology: tc-redirect-tap.** A veth pair straddles the namespace. Its host end
(`vth<digest>`) stays in the host namespace on `br-int` and never moves, so OVS
never loses the device. The peer (`vtp<digest>`) is moved into the netns, and a
TAP there (`tap<digest>`, created `user <uid> group <gid>`) is spliced to it by
two `tc` `matchall`/`mirred` redirects — **both on the `ingress` hook**. A TAP's
ingress is where frames the VMM *writes* appear and its egress is what the VMM
reads, so putting either filter on the egress hook produces a port that binds
and carries nothing. All three names are exactly 15 characters (`IFNAMSIZ`) and
derived from a fixed FNV-1a digest, so create and teardown agree with no
persisted state.

**Why not just move the TAP in.** That was the original design. It was measured
against a real `br-int` + `ovn-controller` and does not work (STR-99): within
30ms of `ip link set <tap> netns <ns>` OVS reports `ofport: -1` and
`error: "could not open network device"`, the device is gone from the datapath
and the OpenFlow port list, and `ovn-controller` releases the `Port_Binding`.

Two consequences worth carrying forward:

- **The failure is silent at the OVSDB level.** The `Port` and `Interface` rows
  survive the move untouched — same UUID, `iface-id` still set — so the port
  still appears in `ovs-vsctl show`. Any health check that looks a port up by
  name, or trusts a row's existence, sees health where there are no packets.
  Check the `error` column, or `ofport != -1`, or the southbound `Port_Binding`.
  The attach path reads back `ofport` and `error` after `add-port` for exactly
  this reason.
- **`ofport` is not stable** across a device's disappearance and return
  (observed 3 → 4). Nothing caches it.

**Teardown** is host-side only: removing the OVS port, deleting the host veth
end (which destroys its peer, and with it the in-namespace devices and their
filters), and — for the NIC that owns it — deleting the namespace. It needs
neither `ip netns exec` nor the namespace to still exist, which is what makes it
work after an agent crash and on the create-rollback path, where the jail's own
artifact cleanup never runs.

Two properties it is worth not breaking. Namespace deletion is scoped to NIC 0,
because namespace lifetime belongs to the *jail*, not to any one NIC — a
multi-NIC sandbox must not have NIC 0's teardown pull the namespace out from
under NIC 1. And the whole teardown is derivable from the **sandbox id alone**:
no jailer config, no ownership. That matters because an agent whose sandbox
runtime has been deconfigured still has jailed leftovers from its previous life
to clean up, and degrading to the VM teardown there would delete `vm-<id>` and a
TAP that never existed while leaving the real `sbx-<id>` port, veth, and
namespace behind — silently, since teardown swallows errors by design.

**MTU** is applied to all three devices from the same `NetworkSpec.mtu` the guest
is given — as it now is for the VM host TAP, which historically kept 1500 even on
a network whose MTU had been lowered for an encapsulated uplink (see the MTU
footgun note above). Two consequences of that VM-path change: it runs on every
reconcile rather than only at create, so it reaches VMs that have been up since
before it existed and a stale stored MTU surfaces then; and OVS derives a
bridge's internal-port MTU from the minimum over its non-internal ports, so the
first VM on a lowered-MTU network pulls `br-int`'s own MTU down host-wide. The
latter is inert in a standard OVN deployment — nothing routes via the `br-int`
internal port — but it is a host-scoped effect of a per-VM setting.

**The guest side is static, not DHCP.** A sandbox's NIC is configured from the
config drive's `network` block (schema v2, STR-101): the init matches the
interface by MAC, sets the address/prefix/gateway per family, applies the same
`NetworkSpec.mtu` the host devices got, and writes `/etc/resolv.conf` and
`/etc/hosts` into the container rootfs. The network's own resolver answers on
link-local addresses, so the init also adds an on-link route to each. The
port's OVN DHCP options are still programmed, so an image running its own
client still gets a lease — the guest simply does not need one, which keeps a
DHCP round trip off the cold-start path. This differs from the VM path, where
cloud-init honours `dhcpEnabled` and omits static addressing; a sandbox has no
cloud-init, and its address is known before it boots. Details in
[sandboxes.md](./sandboxes.md#guest-networking).

**A restored guest is re-addressed over vsock, not from the drive** (STR-104).
A sandbox that came out of *someone else's* checkpoint — a shared warm template,
or a fork of another sandbox's snapshot — has that guest's MAC and address in
kernel memory, and the config drive it was booted from is not the one it holds
a page cache for. So the host repoints the virtio device at this sandbox's TAP
as it loads the snapshot (Firecracker `network_overrides`, 1.12+) and pushes the
L3 configuration over the guest control channel instead, on the same request
that rotates the sandbox's identity. Guest-side that is a flush-and-reapply:
address removal first (which takes the routes that depended on it), then the MAC
with the link down, then MTU/address/routes/resolvers. The MAC matters as much
as the address here — OVN's `port_security` filters on the source MAC of the
frame, so a fork that kept the source's would be up, addressed, and dropped
upstream. A restore **in place** needs none of this: same sandbox, same
identity, and all three device names derive from the sandbox id, so the
checkpoint already names devices that still exist. The old VMM usually still
holds the TAP open when the attachment is realized again, so the TAP is kept
rather than recreated.

Two things about that boundary are worth stating exactly, because both rest on
`port_security` rather than on the guest. The flush is complete for IPv6 (every
non-link-local address on the device, whoever added it) but reaches only the
**primary** IPv4 address, which is all the `SIOCSIFADDR` API can see — so a
forked workload that had added its own IPv4 address with netlink carries it in.
And a fork is loaded *resumed*, so between the load and the re-address the
guest is briefly running with the source's MAC and IP on the fork's own OVS
port. In both cases the frames are dropped at the switch, because the port's
`port_security` was programmed from the fork's own allocation before the veth
went live; what is wrong is only the guest's view of itself.

**Host requirements.** iproute2's `ip` *and* `tc`, plus the kernel's `sch_clsact`,
`cls_matchall`, and `act_mirred` modules. Both binaries are invoked by absolute
path resolved from a fixed candidate list, not via `PATH` — a service manager's
stripped environment must not be able to break a host the start-time probe
declared usable — so a `tc` installed outside that list passes the (`PATH`-based)
preflight check and still refuses every networked sandbox. The preflight hint
names the list for that reason. `tc` is advisory rather than a jailing
prerequisite: without it a host still runs sandboxes, it just refuses NICs.

Networked sandboxes are refused, permanently and visibly, in three cases: an
unjailed agent (no namespace to attach into, and the isolation is the point), a
snapshot restore (STR-104), and an attachment that is not a TAP. That last one is
reachable — `network_mode = "user"` builds the user-mode service on *every*
platform, not just macOS, and an agent with no network service degrades every NIC
the same way. Firecracker's only backend is a TAP opened by name, so the runtime
refuses rather than skipping the device and booting a sandbox with no interface
that the control plane still records as having one.

**Gated per agent, never fleet-wide.** A sandbox `NetworkSpec` reaches only a
host that advertised `sandboxNetworkingCapable` at registration — OVN, the
jailer, and a guest image that configures the interface (STR-103) — and a
sandbox with a NIC only *places* on such a host. The reasoning, the probe, and
the snapshot arm still queued behind it (STR-104) are in
[sandboxes.md](./sandboxes.md#guest-networking).

## Security groups

Stateful, NIC-level firewalling modeled AWS-style and realized as **OVN ACLs
on Port_Groups** (the OpenStack/ovn-kubernetes pattern). The fields first
shipped in wire v20 (v24 added per-rule ACL logging); the current v57 contract
is lockstep and has no per-feature protocol-version gates.

### Model (control plane)

- **`SecurityGroup`** rows are project-scoped with per-project unique names;
  **`SecurityGroupRule`** rows are immutable (edit = delete + recreate) and
  carry direction (`ingress`/`egress`), ethertype (`ipv4`/`ipv6`), optional
  protocol (`tcp`/`udp`/`icmp`) with a destination port range (ICMP: type and
  code), a peer that is a CIDR **or a reference to another security
  group** in the same project, and an optional `log` flag that turns on OVN
  ACL logging for the flows the rule admits. Every rule mutation bumps the
  group's `generation` (the `LogicalNetwork.generation` replay-safety
  pattern).
- **Mandatory default group**: every project has an auto-created, undeletable,
  un-renamable `default` group (rules editable) seeded with AWS semantics —
  allow all ingress from the group itself, allow all egress. Every VM NIC
  belongs to at least one group (`vm_interface_security_groups`); VM create
  attaches the default group when the caller picks none, and detach refuses to
  empty a NIC's set. Tightening the default group's egress does **not** cut
  instance metadata off — that has its own implicit allow, on purpose (see
  §The implicit link-local allows). Denying one VM the service is
  `VM.metadataEnabled`, not a rule (see §The per-instance kill switch).
  `SeedDefaultSecurityGroups` backfilled
  pre-existing projects, adding a **deletable allow-all-ingress rule** to
  projects that already had workloads so agent upgrades could never cut live
  inbound traffic — deleting that rule is how an operator opts a project into real
  ingress filtering.
- Groups referenced by another group's rules, attached groups, and the default
  group refuse deletion (409, schema-backstopped) — attachment counts span
  both join tables, so a group held only by a sandbox NIC is just as
  undeletable.
- **Sandbox NICs are inside the machinery** (STR-102), on the same terms as VM
  NICs: `sandbox_interface_security_groups` mirrors the VM join, sandbox create
  attaches the project default, attach/detach take a `sandboxId`, and the
  assembly reads both join tables. The two halves of the sync reach an agent at
  different times, which is the only asymmetry left:
  - **The group closure** — every group a sandbox NIC attaches, plus the
    transitive closure over rule references — is seeded into
    `DesiredStateMessage.securityGroups`, so a topology authority realizes the
    port groups and ACLs **today**. A port group with no members filters
    nothing, so realizing it early costs an OVN row and changes no traffic —
    and it means the first sandbox port to come up joins immediately rather
    than parking on `DependencyPendingError`.
  - **The per-NIC membership** rides inside the sandbox's `NetworkSpec`, which
    reaches only a host advertising sandbox networking (STR-103). On such a
    host the sandbox port joins the drop group before its veth goes live,
    exactly as a VM's TAP does; on any other there is no `sbx-` port to be a
    member of anything.

  The attach gate is correspondingly two-part for a sandbox (STR-103): its
  host must advertise sandbox networking, so a port exists to be filtered, and
  its site's live topology authority must be able to author the ACLs.
  `SandboxDetail.securityGroupsEnforced` reports the same answer the gate does.

### Wire and rollout

- `DesiredStateMessage.securityGroups` carries the groups the receiving
  agent's *authored topology* needs — groups attached to in-scope VMs plus the
  transitive closure of rule references, so every address-set reference
  resolves. `NetworkSpec.securityGroupIds` carries each NIC's membership.
- Both fields are additive and nil-tolerant. Nil `securityGroups` is "no
  opinion", never "tear down all port groups"; a nil per-NIC list marks the
  port unmanaged (it joins no groups, drop group included), which is what
  keeps legacy traffic flowing for ports created before the feature.
- **The API says when filtering is inert.** `VMDetail.securityGroupsEnforced`
  is false when nothing would author the site's ACLs at all (no controller, or
  an unusable one), so a broken site cannot quietly show attached groups that
  no ACL applies; nil means the VM is unplaced. It and the attach/detach gate
  share one resolution (`SecurityGroupService.realization`, itself resolved
  through `SiteNetworkAuthority`) so they cannot disagree. Per-NIC membership
  is on the same response (`NetworkInterface.securityGroupIds`), absent rather
  than empty when the server didn't load it.
- Per-rule `log` remains an optional field within the exact contract. It changes
  diagnostics, not the rule's enforcing verdict.

### Enforcement (agent)

- One OVN **Port_Group per group** (`pg_<uuid-hex>` — identifier-safe, since
  the name appears in match expressions and in OVN's auto-generated
  `$pg_…_ip4`/`_ip6` address sets, which is also what makes group-reference
  peers work with zero IP bookkeeping). One tier-2 `allow-related` ACL per rule
  at priority 1002, built by the pure `SecurityGroupACLBuilder`
  (`agent/Sources/StratoAgentCore/SecurityGroupReconciler.swift`).
- The site-singleton **`pg_strato_drop`** group holds every managed port and
  provides the default deny: tier-2, both-direction `ip` drops at priority
  1001 (ARP is not `ip`, so address resolution survives) plus tier-0 DHCPv4/v6,
  IPv6 ND/RS/RA, and MLD carve-outs at 1002. MLD is spelled as explicit
  `icmp6.type` values rather than OVN's `mldv1`/`mldv2` predicates, so the
  match parses on every OVN version we support — and it is **asymmetric**: a
  member port may send listener Reports and Dones (131/132/143) but only
  *receive* Queries (130). Letting guests originate Queries would let any
  member win MLD querier election on the shared segment and then stop
  querying, timing out every other guest's multicast state; `pg_strato_drop`
  spans the whole site, so that would cross project boundaries.
- A rule with `log` set maps onto the ACL's `log`/`severity`/`name` columns
  (`severity` pinned to `info`, `name` derived from the rule id so a log line
  names what emitted it). The drop group's own ACLs are never logged — that
  would drown the log in per-guest DHCP and multicast chatter.
- Two revision counters force rewrites on upgrade without waiting for a rule
  edit: `dropGroupRevision` when the drop group's ACL set changes shape, and
  `aclSchemaRevision` when the builder's ACL *construction* changes.
- **Ownership follows the topology-authority split**: port groups and ACLs are
  authored only by the site's network-controller agent (generation-stamped
  full replace of a group's ACL set; teardown = observed managed groups −
  desired), while **membership** is converged by every agent for its own VMs'
  ports — level-triggered each sync (attach/detach on a running VM applies on
  the next nudge, no restart) and at LSP creation, where a not-yet-realized
  port group parks the create on `DependencyPendingError` so a managed NIC
  never boots unfiltered.
- Floating IPs compose without special casing: DNAT'd traffic still traverses
  the LSP, so `to-lport` ACLs see the post-DNAT destination and the external
  source — a FIP'd service is opened with an ordinary CIDR ingress rule.

### The implicit link-local allows

The drop group also carries tier-0 `allow-related` ACLs for egress to the
link-local services, at priority **1003** within that tier. Six of them,
because an OVN ACL match is per family *and* per protocol:

- instance metadata (STR-54): `169.254.169.254:80` and `[fd00:ec2::254]:80`;
- the network's DNS resolver (STR-40): `169.254.0.0/16` and `fd00:ec2::/32`,
  each on **both** udp/53 and tcp/53 — DNS falls back to TCP on truncation, and
  a resolver that answers only UDP breaks every response large enough to set TC
  in a way that reads as an intermittent network fault.

Since every managed port is a drop-group member, **this applies regardless of
which security groups the NIC belongs to, and no rule can override it**.

The resolver carve-out matters more than the metadata one. Without the metadata
allow a default-denied guest loses IMDS; without this one it loses name
resolution outright — including for the SNAT'd egress its security groups *do*
permit — and the symptom reads as a broken network rather than as the policy
outcome it is.

It is deliberate, not a side effect of the `default` group shipping an
allow-all egress rule. **Anyone tightening that group must not expect metadata
to break with it**: without this ACL, a group with no permissive egress rule
would silently blackhole IMDS, and the symptom — a guest hanging while its
cloud-init datasource retries — reads as a broken metadata service rather than
as the policy outcome it is. AWS draws the same line: IMDS reachability there
is not subject to security-group rules either.

**The AWS parallel now includes the kill switch** (STR-185; it did not when
STR-54 landed). AWS pairs "not subject to security groups" with a per-instance
`MetadataOptions` — `HttpEndpoint: disabled`, a hop limit, IMDSv2 enforcement —
and Strato has all three, though two of them fleet-wide rather than per
instance: IMDSv2 is mandatory rather than optional and cannot be weakened, and
the hop limit is `metadata_response_hop_limit` on the agent. Neither is
per-instance, and neither needs to be — see §The per-instance kill switch for
why that is a decision rather than a remaining gap.

The v6 collision that made these carve-outs dangerous is prevented on new
writes and surfaced for old ones (STR-186). `fd00:ec2::254` is a ULA drawn from
the same space as tenant IPv6 subnets, and a network overlapping it would turn
this into a non-overridable allow to a *tenant* address on TCP/80 — the
localport (STR-49) already collides in that scenario, so it was not new, only
newly un-counterable by policy. So **no new tenant IPv6 subnet may overlap
`NetworkResolverEndpoint.v6SpaceCIDR`** (`fd00:ec2::/32`):
`validateAddressing6` rejects one an operator types, and `makeULASubnet64`
nudges a generated one
— a ~1-in-2^24 draw — into the neighbouring prefix. The reservation is a typed,
non-optional CIDR so a spelling error cannot make all three checks fail open.
It covers the whole documented `/32` rather than the containing `/64`, because
that is how the space is described everywhere else and it includes the
per-network resolvers as well as metadata. The realistic vector was always the
typed subnet, not the drawn one: `fd00:ec2::/64` is a plausible thing for
someone to enter precisely because it looks tidy.

An existing `logical_networks.subnet6` can still overlap the reservation if an
operator entered it before STR-186. The control plane cannot safely renumber
that network behind its guests' backs, so every startup logs a warning naming
each colliding network until an operator moves it. Those rows continue to run,
but any IPv6 edit — including a gateway-only change or a bare `ipv6Enabled:
true` — revalidates the stored subnet and returns `400` until it is moved. This
is deliberate: an unrelated edit must not bless an address range whose service
carve-outs point into tenant space.

The v4 side is *not* symmetric, and deliberately so: `169.254.0.0/16` is
link-local (RFC 3927), so a tenant subnet drawn from it is a misconfiguration
in its own right rather than a plausible allocation, and nothing rejects one
today. An operator who insists on numbering a network out of link-local space
inherits both carve-outs pointed at their own addresses.

The link-local allows and the metadata kill switch now live in system tier 0,
ahead of both tenant policy layers. Their priorities still order policy *within*
that tier: the metadata deny at 1004 wins over the service allow at 1003. A
tenant NACL deny or security-group default drop cannot strand platform traffic.

Three scoping decisions, each narrowing what the carve-out opens:

- **Egress only, and stateful.** Replies return on the connection's conntrack
  state (`allow-related` commits it; ovn-northd's established bypass in
  `ls_out_acl` sits far above the drop). A standing `to-lport` allow would
  instead admit *unsolicited* inbound traffic sourced from the metadata
  address to every managed port in the site — which the DHCP carve-outs accept
  because DHCP has no connection to key off, and this does not need to.
- **Port 80 only**, not the whole address: the namespace terminates nothing
  else, so a wider match would only widen what a guest may probe on its own
  chassis.
- **On the site-wide drop group**, so it also lands on ports whose network has
  `metadataEnabled` off. Harmless: that switch publishes no localport, so a
  guest treating the address as on-link ARPs or NDs for it and nothing
  answers, while one that has no such route hands the packet to its default
  gateway and the logical router drops it — same outcome either way, and the
  alternative (a per-network port group) is a whole new object lifetime bought
  for the ability to deny traffic that already goes nowhere.

`dropGroupRevision` is **6** (4 added the metadata allow, 5 the resolver, and 6
widened the resolver carve-out to the full per-network link-local space). STR-33
does not change that counter. It bumps **`aclSchemaRevision` from 2 to 3** so
the topology authority rewrites every managed security-group ACL into the new
tier layout without waiting for an unrelated rule edit. `needsACLRewrite`
still refuses to replace an observed generation newer than its plan, so a
stale desired payload cannot strip newer policy back off.

### The per-instance kill switch

`VM.metadataEnabled` (STR-185, wire v39) is the per-workload lever the allow
above deliberately shipped without: an opt-*out*, defaulting on, that denies one
VM the metadata service without moving it to a network of its own. It is EC2's
`MetadataOptions.HttpEndpoint`, and it exists because an SSRF bug in a guest
workload is the classic route to whatever instance identity the document
carries — so the workload you most want hardened is a single one, not a network.

**It is enforced twice, and the two layers answer different failures.**

- **The listener refuses the caller** (`MetadataResponder`, step 4), after
  identifying it and before the token handshake, with the same opaque `404` an
  unknown address gets. This is the layer that makes the switch *unconditional*:
  it needs no port group, so it holds for a NIC with no security groups at all
  and it holds while the site's topology authority is still on an older build.
  Throwing the switch also revokes any session the guest already minted, rather
  than only refusing the next request carrying it.
- **An ACL drops the packets**, on a second site-singleton port group
  `pg_strato_no_metadata`, at priority **1004** — the space reserved above the
  allow. This is the layer that makes it a *kill switch* rather than a refusal:
  the guest cannot reach the chassis, so it cannot probe the endpoint, and
  nothing a tenant can write reaches 1004, so an allow-all egress rule does not
  undo it. Two ACLs, one per family, matching the **whole address** rather than
  TCP/80 — the allow is narrowed to the port because a wider allow would only
  widen what a guest may probe, and the deny wants exactly the opposite.
  `drop`, not `reject`: a blackhole is what a disabled endpoint looks like, and
  a refused connection would tell a probe that something is deliberately in the
  way. `NetworkResolverEndpoint.reservedIndexes` is what lets the match be that
  wide without shadowing the resolver carve-out that shares `169.254.0.0/16`.

Membership follows the existing split exactly: the group and its ACLs are
authored by the topology authority (unconditionally, so a port never waits a
sync for it to exist), while each agent puts *its own* VMs' ports in it — from
the same `reconcileMembership` pass that joins a port to its security groups,
and from `joinSecurityGroups` at LSP creation so a fresh VM is never briefly
able to reach what its operator switched off. An unmanaged NIC
(`securityGroupIds` nil) is in no port group and so gets no deny; the listener
covers it, which is why that layer is the one that decides.

`serviceEnabled` is part of the protocol major 1 baseline. Every registered agent
therefore applies the switch; there is no placement, capability, or controller
version gate.

Two things the switch deliberately does **not** cover:

- **Sandboxes.** The listener serves `InstanceMetadata`, which only
  `DesiredVMState` carries, so a sandbox has no document to switch off and its
  port never joins the deny group.
- **The hop limit and IMDSv2 enforcement**, AWS's other two `MetadataOptions`.
  Both exist, both fleet-wide, and making either per-instance would buy nothing
  here. IMDSv2 is mandatory and there is no v1 to enforce against
  ([ADR 0006](../adr/0006-imds-session-auth.md)) — a per-instance
  `HttpTokens: required` would toggle between "required" and "required". The
  hop limit is `metadata_response_hop_limit`, already 1 by default, which is the
  value AWS's per-instance knob exists to let you *lower to*; the reason it is
  per instance there is a decade of instances launched at the old default of 64,
  which Strato does not have.

Editing the switch does **not** bump the VM's generation, like the network's
`metadataEnabled`: nothing about how the VM is realized changes, and both
enforcement points are level-triggered — `MetadataStore` applies at an equal
generation for exactly this class of edit, and membership converges every sync.
The update therefore rings the VM's placement directly rather than riding a
mutation's dispatch.

### Known limitations / follow-ups

- Group-reference peers match only addresses OVN knows from LSP `addresses`.
- A sandbox's groups are realized on every topology authority, but its NIC is
  only a member of them on a host that advertises sandbox networking (STR-103
  — see the model section above).
- ACL meters/stats remain a follow-up — `log` is wired, `meter` is not, so a
  chatty logged rule has no rate limit.
- The per-network resolver puts one interface and one `ip rule` per network in
  the **host** namespace. Forwarding off, loose `rp_filter`, ARP scoped to the
  interface's own addresses, RAs ignored, an ingress policer and a source-keyed
  rule fence it (see [ADR 0008](../adr/0008-resolver-in-host-namespace.md)), but
  it is a larger host-side surface than the chassis-namespace design it replaced.
  It also inherits a host setting it does not own: a host with
  `net.ipv4.conf.all.rp_filter=1` drops every guest query, which the agent's
  preflight reports rather than fixes.
- Resolver indexes are allocated fleet-wide from ~65k addresses and are never
  reused while a network holds one; exhaustion is a `409` on network create.
- A site whose network-controller is stale or unhealthy can leave the resolver
  carve-out absent for every port in the site, including ports on hosts that
  already run a resolver. On a network whose guests are in a restrictive
  security group that reads as a broken resolver until the authority recovers.

## Network ACLs

Network ACLs (NACLs, STR-33) are the stateless network-level complement to
stateful NIC security groups. One optional **`NetworkACL`** attaches to a
`LogicalNetwork`; its OVN ACL rows attach directly to that network's logical
switch, so the policy applies regardless of each port's security-group
membership. Existing networks have no ACL row and are not backfilled: filtering
begins only when an operator explicitly creates one.

### Model and API

- **`NetworkACLRule`** rows are immutable (edit = delete + recreate). Ingress
  and egress have independent rule-number spaces from 1 through 32766; lower
  numbers run first. A rule carries an `allow` or `deny` action, address family,
  required source CIDR (ingress) or destination CIDR (egress), and optional
  `tcp`/`udp` ports or ICMP type/code. Each ACL accepts at most 100 rules.
- Both directions have an implicit default deny. Creating the ACL before adding
  rules therefore blocks unmatched IP traffic in both directions immediately;
  deleting the ACL removes network-level filtering but leaves NIC security
  groups in force.
- The nested API is `GET`/`POST`/`DELETE /api/networks/{networkId}/acl`,
  `POST /api/networks/{networkId}/acl/rules`, and
  `DELETE /api/networks/{networkId}/acl/rules/{ruleId}`. It inherits the owning
  network's `network:read` and `network:update` permissions rather than creating
  a second IAM resource tree.
- Every rule mutation advances both the ACL generation and its logical
  network's outer generation. Deletion advances the network generation in the
  same transaction, preventing an older desired payload from resurrecting the
  last removed policy.

### Wire, authority, and OVN tiers

Wire v53 adds `DesiredNetworkState.networkACLs`. `nil` means the receiving agent
has no opinion, `[]` authoritatively tears down managed switch ACLs, and the
schema-enforced one-element list carries the full current policy. It shipped as
a former-JSON exact-version change and is part of the protocol major 1 baseline,
not a `supportsNetworkACLs` capability. The site's
live overlay topology authority is the only agent allowed to write the shared
logical-switch rows.

OVN priorities do not compose switch ACLs and port-group ACLs as two independent
policy boundaries: the highest-priority matching terminal verdict would let one
layer bypass the other. Strato uses OVN's tier and `pass` semantics instead:

| OVN tier | Owner | Behavior |
| --- | --- | --- |
| 0 | System services | Terminal DHCP, IPv6 control, metadata, and resolver allows; metadata kill-switch deny |
| 1 | Network ACL | API `deny` becomes `drop`; API `allow` becomes `pass`; unmatched IP traffic drops |
| 2 | Security group | Stateful `allow-related` rules and the managed-port default drop |

The agent maps rule number `n` to OVN priority `32767 - n`, leaving priority 0
for each direction's implicit default drop. A network `allow` deliberately maps
to `pass`, not terminal `allow`: it advances to tier 2, so a new flow must satisfy
both the network ACL and its applicable NIC security groups. System traffic
stays in tier 0 so tenant policy cannot strand services the platform needs to
configure and identify guests.

Before attaching any tier-1 policy, the topology authority rewrites all planned
security-group ACLs with tier-aware builder revision 3 and verifies that
revision from OVN. This prevents an old tier-0 security-group allow from
bypassing the new network layer during rollout.

Network ACL replacement is full-policy and generation stamped, but mixed
allow/deny rules cannot use a create-all-before-delete-all swap: opposite
verdicts at the same priority have undefined ordering in OVN. The reconciler
therefore fails closed in stages:

1. Attach temporary priority-32767 drops in both directions, above every user
   rule.
2. Remove old positive verdicts, then old drops.
3. Attach the new implicit defaults, explicit drops, and positive verdicts.
4. Remove the temporary guards and stamp the logical switch with the completed
   generation.

An interrupted replacement can temporarily deny a permitted flow, but cannot
let an old positive verdict outrank the guard and open traffic the new policy
blocks. Guards have their own managed row kind and are reused across retries,
so the next level-triggered sync can safely finish an incomplete generation.
Teardown only removes ACLs attached to that switch with Strato's managed
network-ACL ownership markers, leaving operator and other subsystem rows
untouched.

### Established-flow limitation

The NACL rules themselves are stateless and never create connection-tracking
state. OVN's later tier-2 `allow-related` security-group verdict does: OVN
documents that established return traffic admitted by that state cannot be
changed by another ACL. Consequently, editing a network ACL is deterministic
for new packets but cannot retroactively block the return side of an already
established security-group connection. Exact AWS-style independent return-path
filtering would require a data-plane enforcement point before OVN's stateful ACL
shortcut, not another priority assignment. See
[ADR 0010](../adr/0010-layer-network-acls-with-ovn-tiers.md) for the composition
and rollout decision.

## OVN dynamic routing (native, 25.03+)

OVN gained native dynamic routing in **25.03** (experimental; latest docs
26.03). Key facts that shape our design:

- **OVN still does not speak BGP.** It relies on an external daemon (**FRR**)
  on each chassis. What's native is the _plumbing_: set `dynamic-routing=true`
  on a logical router and `dynamic-routing-redistribute` (`connected`,
  `static`, `connected-as-host`); `ovn-northd` fills an `Advertised_Route`
  table, `ovn-controller` installs it into a Linux **VRF** via Netlink; FRR
  (with `redistribute connected`) advertises to peers. Inbound routes flow back
  via a `Learned_Route` table.
- **What it advertises (overlay → fabric):** connected/tenant routes, static
  routes, **NAT external IPs (floating IPs)**, and **LB VIPs**.
- **What it does NOT do:** build the underlay. Underlay reachability between
  hypervisors is assumed to already exist (that is Layer 0).
- **What it replaces:** the separate `ovn-bgp-agent`. North-south advertisement
  becomes OVN NB configuration + FRR, instead of a bespoke agent.
- **Version floor:** Strato needs OVN 26.03, the first with
  `dynamic-routing-vrf-id`, and it is still marked experimental. Native
  BGP-**EVPN** was still unsettled as of OVSCon 2025 — treat plain BGP
  redistribution as real, EVPN as emerging.

Implication: floating-IP advertisement is OVN config (router/router-port
options) + shipping FRR on egress hosts, not a custom agent.

### What each host of a routed site announces

At a routed site ([ADR 0017](../adr/0017-routed-site-uplinks.md)) each host
announces exactly the addresses that live on it (STR-443): the floating IPs of the
VMs that run there, and for each project whose gateway is active there, its uplink
address and the floating IPs of its load balancers. When a VM or a gateway moves,
its addresses go with it.

- **Advertiser routers.** The site's network controller gives every host one OVN
  router, `adv-<chassis>`, tied to that host (`options:chassis`) and connected to
  the uplink switch. It has no address and carries no traffic. With
  `dynamic-routing-redistribute=lb,nat` and `-local-only=true`, OVN on that host
  writes the host's own addresses to kernel table 4200 as blackhole routes. They
  are there to be announced. Traffic never uses that table.
- **Load balancers.** A floating IP that leads to a load balancer is an address of
  the load balancer in OVN, not a NAT rule (STR-445). NAT to the load balancer's
  inside address can't work: no port has that address, so OVN drops the packet
  after the translation. OVN lists the inside address in table 4200 as well, and
  FRR's filter keeps it on the host.
- **A load balancer without healthy backends** stays announced, and connections to it
  time out. Its floating IP is announced from the time it is attached until it is
  detached. Withdrawing it on failed health checks would make every router follow
  the health of an application, and the client couldn't connect either way.
- **FRR** announces table 4200 and filters it. The table is the only thing the two
  sides share, so something else can fill it later. ADR 0017 expects that for very
  large sites, because OVN stores a row for every address on every host.
- **Joining and leaving.** The control plane sends the OVN name of each host of the
  site. A host that is only down stays in the list and keeps its router. A site
  that becomes a LAN, or has no project with external access, has no advertisers.
- **Stopping `ovn-controller`.** A normal stop takes the host out of OVN and clears
  table 4200, so its addresses are withdrawn until it starts again. With
  `ovn-appctl exit --restart` the routes stay, and so do they after a crash.
- **OVN version.** The site's `ovn-northd` must be 26.03 or later. With an older one
  the networks with external access report an error, and nothing is announced.

`ovn-northd` 26.03.0 has a bug that the agent works around. It looks up a floating
IP's port only when it computes the announced routes, and creating the port later
doesn't make it compute them again. Such a floating IP counts as on no particular
host, so all hosts announce it. This happens whenever a VM with a floating IP
starts and gets a new port. The host that creates a port therefore updates
`strato-announced-ports` on the first advertiser router, which makes `ovn-northd`
start over. The network controller checks the same value on every pass. While a
floating IP's VM has no port at all, all hosts announce the address, and packets to
it are dropped.

`ovn-controller` 26.03.0 has another one (STR-451). It works out the routes of an
advertiser router when that router's own port changes, but the router only counts
once the host has claimed the switch's port as well. When the switch's port came
last, some hosts announced nothing until something made them start over, such as
`ovn-appctl -t ovn-controller inc-engine/recompute`. So the agent creates the
switch's port first and the router's port after it, and replaces both when the
switch's port is missing.

### Announcing private subnets at a BGP site

A BGP site can announce a network's private subnets, so that outside clients reach
its VMs at their private addresses without a static route (STR-448). It is off by
default and set per network, with `PUT /api/networks/{id}/announcement`. Security
groups apply as usual.

**Who may turn it on.** Everything outside a site shares one routing table, so
announcing a range takes it away from every other project there. The permission is
therefore its own, `network:announce`, and no built-in role has it. A custom role
can grant it.

**What is refused.** The network needs external access, and the site needs a range
of uplink addresses, which gives each project's router its own. Only private ranges
can be announced (RFC 1918, 100.64.0.0/10 and `fc00::/7`). The subnet may not
overlap another announced network at the site, or the site's floating IP pools,
uplink ranges and gateway subnets. While a network is announced, its subnets and
external access can't change, and neither can the site in a way that breaks these
rules. The agents of all the site's hosts have to be new enough
(`network/bgp-site-v1`).

**How it works.**

- **A table per project.** The project's router in OVN gets
  `dynamic-routing-vrf-id` with a number from 10001 to 14000 that no other project
  at the site has. Only the ports of its announced networks get
  `dynamic-routing-redistribute=connected`. OVN then writes exactly those subnets to
  that kernel table, on the project's active gateway host and nowhere else. When the
  gateway moves, the routes move too.
- **FRR** on every host announces all of these tables. The outbound filter names each
  announced subnet exactly, so neither a part of it nor anything else gets out.
- **The way in.** Every host has a route for the subnet to the project's router on
  `br-ex`. Only the active gateway host can use it, because OVN drops the traffic
  anywhere else. The route has the metric `4261412864`, which FRR reads as the
  distance 254, so on the other hosts the route learned over BGP wins.
- **Address translation.** Replies to a connection from outside keep the VM's private
  address. A connection that a VM opens itself still leaves with the project's
  outside address.
- **Floating IPs** on an announced network are translated on the project's gateway
  host, instead of on the VM's own. The VM's host would translate its replies to the
  floating IP even when the client had used the private address. Their traffic takes
  one more hop, and their connections are interrupted when the setting changes.
- **The host's firewall** lets packets with a private source address leave OVN only
  if they are replies.

**A host that uses the range itself.** The control plane doesn't know the networks
that a host is on. If a host has an address, a next hop or a more specific route
inside an announced subnet, routing it to OVN could cut the host off. That host
leaves the network out and logs a warning, and its uplink keeps working for
everything else. If it is also the project's gateway host, the network can't be
reached until the gateway moves. Docker's default `172.17.0.0/16` counts as such a
range on a host that runs Docker.

The setting has a type, and `routes` is the only one. EVPN could be another one
later, for projects whose subnets overlap. Each project having its own table is a
step towards that too.

### FRR's config at a BGP site

At a BGP site ([ADR 0017](../adr/0017-routed-site-uplinks.md)), the agent on every
host writes FRR's config (STR-435). The site gives the AS number and the address
pools, and `[host_uplink]` in the agent's config gives the host's loopback and its
upstream links.

- **Setting it up.** Give every host its loopback and links in `[host_uplink]`
  first, and a range of uplink addresses to the site. Then choose "Routed over BGP"
  in the site's Uplink dialog. The AS number is the hosts' own, and every host has
  the same one. The upstream routers need another. The IPv4 gateway is an address in
  the floating IP range, which every host answers for. The control plane refuses the
  type while a host's agent lacks `network/bgp-site-v1`. It can't see the links or
  the routers: a host without them reports why its uplink doesn't work, and the
  dialog shows that.

- **Sessions.** Each link gets a BGP session without addresses, or one to the
  neighbor's address when the link names one. Every session has BFD and its own
  timers (3 and 9 seconds). Routes with the same path length are used together,
  over all links. A session to an IPv4 or IPv6 address carries only that family.
- **Announcements.** The host announces its loopback, the routes in kernel
  table 4200, and those in the tables of projects with
  [announced networks](#announcing-private-subnets-at-a-bgp-site). The outbound
  filter lets through only the host's own loopback, single addresses (`/32` and
  `/128`) from the site's pools and the announced subnets, and only routes that
  start on this host. Without that last part a host with two links would pass one
  router's routes on to the other.
- **Loading.** The agent checks a new config with `vtysh -C`, loads it with
  FRR's `frr-reload.py`, and only then saves it as `/etc/frr/frr.conf`. The
  script changes only the lines that differ, so other sessions stay up. If the
  config fails to load, the agent puts the saved one back and waits 10 minutes
  before it tries the same one again. FRR and the host therefore always start
  from a config that worked, also when the control plane can't be reached.
- **Ownership.** The agent replaces the file that FRR's packages install, and
  never a config that someone else wrote. `manage = false` under `[frr]` keeps
  the agent away from FRR. When a site stops being a BGP site, the agent leaves
  FRR as it is, because the host may have no other way to the control plane.

- **First config.** A host with only routed links reaches the control plane
  through FRR, so FRR needs a config before the agent has any settings. The
  installer runs `strato-agent setup-frr`, which writes one from `[host_uplink]`
  and an AS number (STR-437). It has no address pools, so it announces only the
  loopback, and a comment marks it as the first config: `setup-frr` may replace
  that one, but not one with the site's pools. See
  [hosts with only routed links](../deployment/agents.md#hosts-with-only-routed-links).
- **systemd-networkd.** When networkd starts, it deletes routes, next hops and
  rules that it didn't make. BGP stays up and FRR doesn't notice, so the host
  would stay cut off. Before the agent first loads a config, it writes a networkd
  setting that turns this off, and never changes that file again.
- **Health.** The agent reports FRR with its other dependencies. At a BGP site a
  stopped FRR, a config that failed or no session at all is unhealthy, and one
  session of several being down is degraded. At other sites FRR isn't needed, so
  a stopped FRR is mentioned but healthy. The site's uplink settings show a warning
  for each host whose FRR needs attention.

The agent doesn't roll back a config that loads and then doesn't connect, such as
one with an AS number the upstream router refuses.

FRR must be 10.0 or later, which `redistribute table-direct` needs, with `bgpd`
and `bfdd` turned on in `/etc/frr/daemons`. The installer does that. `frr-reload.py` undoes every line that
the config file doesn't have, including the ones FRR adds by itself. A change to
the generated config should therefore be compared with `show running-config` on a
real FRR.

### Peered sites

At a peered site (STR-447, [ADR 0017](../adr/0017-routed-site-uplinks.md)) the
router in front of the hosts knows nothing about BGP. It has one static route per
address pool, to an address that the hosts share. The host that holds the address
passes each packet on to the host that it is for.

- **Setting it up.** In the site's Uplink dialog, choose "Routed between hosts".
  The IPv4 gateway is an address in the floating IP range, which every host answers
  for. The shared address is a free one on the hosts' own network. After saving, the
  dialog shows the exact static routes for the router, and the API returns them as
  `staticRoutes`. With IPv6, there is a second gateway and a second shared address.
- **One subnet.** All hosts need an address in the shared address's subnet. A router
  between two hosts couldn't know which of them has a floating IP. Agents report their
  hosts' addresses in each heartbeat. The control plane refuses the settings with the
  names of the hosts that don't fit, and warns about one that joins or moves later.
  That host takes no part. With IPv6, both addresses have to be on the same network
  card of each host. A host where they aren't says so and takes part with IPv4 only.
- **Agent version.** The control plane refuses the type while a host's agent lacks
  `network/peered-site-v1`, and doesn't let such a host join through the API. One that
  enrolls into the site is named in a warning and is never a gateway host.
- **Routes between hosts.** The hosts have BGP sessions with each other over IPv4, for
  both address families, in AS 64512, which never leaves the site. The two hosts that
  joined first are route reflectors. Up to 8 hosts, every pair has a session as well,
  so routes don't depend on the reflectors. FRR announces what it does at a BGP site:
  single addresses from the pools that live on this host, out of kernel table 4200.
- **Password.** The control plane makes one per site, stores it encrypted and sends it
  to the site's agents. BGP uses it to sign each packet (TCP MD5). It changes when a
  site stops being peered and becomes it again. It is in `/etc/frr/frr.conf`, which
  only root and the `frr` user can read.
- **The shared address.** FRR's `vrrpd` decides who holds it. The VRRP group is the
  last part of the IPv4 address, so another VRRP user on that network must not have the
  same group. Each host has the address on devices of its own, `strato-vip4` and
  `strato-vip6`, with the MAC address that VRRP prescribes. FRR turns them on only on
  the holder. The agent also stops the network card from answering ARP requests for
  addresses that aren't on it. The holders for IPv4 and IPv6 can be different hosts.
- **AppArmor.** Ubuntu 26.04 has a profile for `vrrpd` that doesn't allow raw sockets,
  which VRRP needs. FRR then runs, but no host ever takes the shared address (STR-449).
  Before the agent loads a config with VRRP, it adds `capability net_raw,` to
  `/etc/apparmor.d/local/vrrpd` and reloads that profile. Each start of the agent
  reloads it once, in case the last run stopped in between. `vrrpd` doesn't try again by
  itself, so the agent turns the VRRP group off and on once. A group that doesn't start
  makes FRR degraded, or unhealthy when the host has no session either.
- **VRRP priorities.** Every host has its own, by the order of their addresses. With
  equal ones, all hosts would keep the IPv6 address after an outage, because FRR sends
  IPv6 advertisements from the same source address on every host.
- **When a host fails.** Another one takes the shared address after 1.5 to 2 seconds.
  A host that restarts leaves it there. One that only lost its network may take it
  back, which costs about 2 seconds more, until it has learned the routes again.
- **Limit.** All traffic from outside goes through the holder's network card. Traffic
  to the outside leaves from each host directly.

`show vrrp` and `show bgp summary` in `vtysh` tell which host holds the address and
whether the sessions are up. `vrrpd` has to be on in `/etc/frr/daemons`, which the
installer does. VRRP has no password, so anyone on the hosts' network can take the
shared address, as they can with any address there.

## Phased roadmap

Ordered by dependency. Priorities noted; the top product ask is **multi-node
single network within a site** (Phase 2).

### Phase 1 — Foundations + single-node L3 _(no new infra)_ — **implemented**

- Make network (and router) realization **first-class in reconciliation**,
  rather than implicit via `VMSpec.networks`.
- Model a **logical router** in the control plane (per-network or per-project)
  and an "uplink/external" concept.
- Agent: create logical router + router port + **SNAT** in `NetworkServiceLinux`
  (SwiftOVN already wraps `Logical_Router`, `Logical_Router_Port`, `NAT` with
  attached-creation overloads).
- **Result:** VMs get outbound internet + cross-switch east-west _within a
  node_. Works on the current per-agent-local-NB model.

**As built:**

- Networks ride the periodic `DesiredStateMessage` as a first-class
  `networks: [DesiredNetworkState]` list (wire protocol v3, additive/tolerant).
  The control plane emits the networks an agent's VMs reference, each tagged with
  a **`routerKey`** and an `externalAccess` flag; `LogicalNetwork` gains
  `external_access` + a `generation` counter.
- Router scope is **per-project**: networks sharing a project share one logical
  router (cross-switch east-west); a project-less (global) network keys its
  router on its own id. `routerKey` is derived, not a separate table.
- The agent reconciles level-triggered and idempotent via the pure
  `NetworkReconciler` in `StratoAgentCore` (plan + teardown diff), with the live
  OVSDB side effects in `NetworkServiceLinux` behind a `NetworkActuator`.
- All Strato-managed OVN object names are derived from **UUIDs**, never
  user-chosen network names (`OVNNaming`): tenant switches are `net-<networkId>`,
  routers `lr-<routerKey>`, etc. This keeps user names out of OVN's shared
  namespaces, so a network name can't collide with a provider/router object. The
  `NetworkSpec` a VM carries includes `networkId` so its port lands on the same
  UUID-named switch the reconciler creates. On upgrade from an older agent that
  named switches after the network, the reconciler **renames the switch in
  place** to the UUID name — a rename keeps the same OVSDB row, so existing VM
  ports and their dataplane bindings migrate without re-creation.
- Teardown identifies Strato-owned objects by a `strato-managed` external-id
  (switches also carry `strato-role`, `external` or `tenant`), never by name
  prefix alone, so operator or other-feature objects are never candidates.
  Tenant switches from agents that predate the marker are recognized by their
  UUID-derived name together with the description those agents stamped.
- **Deleting a network** removes its ports first and then, once nothing is
  attached to the switch, its `DHCP_Options` rows and the switch. A workload port
  that is still there defers both to a later pass.
- SNAT egress uses an external logical switch with a `localnet` port on a
  configured physnet, mapped to a provider bridge, plus a gateway router port and
  a default route. The agent binds the gateway router port to chassis with
  `Gateway_Chassis` rows (its own, or the site's gateway hosts, below) — OVN only
  programs the centralized SNAT on the chassis holding the gateway port, so
  without a binding the NAT rule sits unprogrammed and traffic egresses un-NAT'd (issue #372). It requires an **operator-configured, dedicated
  external IP** (`[ovn_uplink] external_cidr` in the agent config) that the host
  does not own — the OVN router port claims that address, so auto-detecting and
  reusing the host's own IP would cause an ARP/address conflict. Without the
  uplink config, routers and east-west are realized but no SNAT
  (`externalAccess` has no effect).
- **The uplink bridge on every host (STR-434).** OVN handles a floating IP on the
  host that runs the VM, so every host needs its own connection to the outside
  network, not only the network controller's. `HostUplinkPlan` compares the host
  with what is asked for on every sync, before the topology authority check:

  - It creates the provider bridge, maps it in `ovn-bridge-mappings`, and attaches
    the card from `[host_uplink] interface`. Without that setting, the operator
    attaches a card. The physnet name must be the same on every host of a site.
  - It sets `ovn-monitor-all=true`, unless the operator has set a value. Without
    it, a host can keep answering for a floating IP whose VM has moved away.
  - A host asks for this when its site has uplink settings, or when it has
    `[ovn_uplink]` or `[host_uplink] interface`.
  - The agent never attaches a card that carries an address or a route, or that a
    bond, VLAN or Linux bridge uses, because the host would lose it. If an attached
    card gets an address later, the agent takes it off the bridge again.
  - On a host with one card, an operator moves the card and the host's addresses to
    the bridge with `strato-agent host-uplink move`, which undoes itself when the host
    loses its connection (STR-440). The agent changes nothing while that runs, and
    leaves the card alone afterward. See
    [Hosts with one network card](../deployment/single-nic-ovn.md).
  - A physnet that an operator has mapped to another bridge is left alone.
  - The `site_uplink` dependency says whether the host is connected, and why not.
    The site's uplink settings repeat it as a warning. It doesn't affect placement:
    a VM on such a host runs, but its floating IP doesn't work.
  - What the agent adds is marked in OVS (`strato-uplink-*` in `external_ids`). Once
    nothing asks for an uplink, it removes exactly that, and takes a card down that
    was down before. Its bridge stays while it has another port, an address, a VLAN or
    another mapping.
- **One uplink address per project (STR-425).** Every project with external access
  at a site has a router, and a router needs an address of its own there. Routers
  that share one also share the MAC derived from it, so the provider bridge sends
  replies to whichever router spoke last. `external_cidr` holds a single address,
  which is enough for one project. For more, give the site a range with
  `PUT /api/sites/{id}/uplink-addresses`:

  - `SiteUplinkAddressService` assigns one address (and one from the optional
    IPv6 range) to each project that has a network with external access there. The
    project keeps it until its last such network goes. A network that would need
    an address when none is free is refused with `409`.
  - Desired state carries the address on each network. The agent uses it for the
    gateway router port, its MAC and the SNAT rules, and takes the prefix and next
    hop from `[ovn_uplink]`. An IPv4 address outside that subnet, or equal to the
    gateway, is an error on the network, and so is such an IPv6 address on a
    network with IPv6. IPv4 keeps working when only the IPv6 address is wrong.
  - An address can go to another project as soon as it is free. The agent takes
    obsolete routers off the uplink before it sets up any router, so two routers
    don't hold it at once.
  - The range must be free on the provider network, and `external_cidr` itself is
    no longer used by a router. The range may lie inside a floating IP pool:
    neither side assigns what the other has.
  - An agent from before STR-425 ignores the address. While such an agent is the
    site's network controller, networks report `uplinkWarning` and no
    `uplinkAddress`. Update the agent before you point routes at the addresses.
  - Without a range the routers use `external_cidr`. The site's uplink addresses
    then carry a `warning` that says what is missing, and networks report
    `uplinkWarning` once a second project at the site has external access.
  - Set the IPv6 range too when the uplink has `external_cidr6`. Without it the
    routers keep sharing that address.
- **Uplink settings of a site (STR-433).** What all hosts of a site must agree on
  is set once, with `PUT /api/sites/{id}/uplink` or the Uplink dialog on the Sites
  page: the outside network's gateway for IPv4 and optionally IPv6, and which
  hosts may be gateway hosts.

  - Every agent of the site gets the settings as `DesiredStateMessage.site_uplink`,
    not only the network controller. A change reaches them without a restart.
  - They replace the prefix and next hop from `[ovn_uplink]`, for both address
    families. Without an IPv6 gateway in the settings, routers get no IPv6 uplink
    even when a host has `external_cidr6`.
  - With settings and a range of uplink addresses, a host needs no `[ovn_uplink]`
    section. Without a range, the network controller still needs `external_cidr`
    for its address.
  - The range must lie inside the gateway's subnet. Routers and floating IPs never
    get the gateway's address.
  - Which of the chosen gateway hosts carries a project's traffic is described
    under "Gateway hosts" below.
  - An agent that is too old keeps its own configuration, and the site's settings
    name it in a warning.
  - A site without settings behaves as before.
- **Routed sites (STR-441).** At a `bgp` or `peered` site the provider bridge has no
  network card. The kernel of each host routes between the bridge and the host's
  upstream links, so `HostUplinkPlan` sets up more than at a LAN site:

  - The bridge has the site's gateway address, and the same MAC address on every
    host (`other-config:hwaddr`, derived from the gateway's address). OVN stores one
    MAC address for the gateway, and all hosts use it. Ranges outside the gateway's
    subnet get a route to the bridge, with `proto 83`.
  - Routers have `/32` and `/128` uplink addresses, so OVN sends everything to the
    gateway, also what is for another project. Their default route names its
    `output_port`, because the next hop is in no subnet of theirs.
  - The kernel forwards IPv4 from the bridge and the upstream links, and from no
    other device. The links are the ones in `[host_uplink] links`, or else those of
    the default routes. Reverse-path filtering goes from strict to loose there.
    Connections are spread over equal routes by their ports too.
  - IPv6 forwarding is on or off for the whole host. Before the agent turns it on,
    it sets `accept_ra=2` on devices that listen to router advertisements, which
    they otherwise stop doing. It also adds a rule that forwards nothing from the DNS
    resolver's ports (`ip -6 rule`, `iif <port> prohibit`), because the kernel ignores
    `forwarding=0` on a single device for IPv6.
  - Tunnels to other hosts use `[host_uplink] loopback`, so they survive the loss of
    a link. An `encap_ip` in the config wins. The agent doesn't add the loopback to
    the host here; at a BGP site FRR's config does.
  - A host that has an address or its default gateway inside one of the site's ranges
    is refused, and so is a card on the bridge.
  - The agent reads the `nftables` rules of the forward hook, which `iptables` uses
    too, and follows a made-up new connection through them. If one is certain to be
    dropped, the host's `site_uplink` dependency says by which chain. Docker, ufw and
    firewalld all do that by default. The agent doesn't change their rules. A rule it
    can't judge counts as letting traffic through.
  - Undoing it restores what the agent changed, except for settings that apply to
    the whole host: IPv6 forwarding with `accept_ra`, `all.send_redirects` and the
    multipath policy. Turning off IPv6 forwarding would reset it on every device.
  - When a LAN site becomes routed with the same gateway address, the agent announces
    the new MAC address to the routers, and outside traffic is back after about a
    second. OVN ignores the kernel's own announcement at a router with a `/32`. The
    other way round, routers may keep the old one until it expires after two minutes
    (`mac_binding_age_threshold` on routers on the uplink switch).
  - `[host_uplink] path` names how traffic leaves the host. `kernel` is the only
    choice so far. A path inside Open vSwitch, for smart NICs, would be another.
  - A Linux bridge or veth device that is an upstream link has to be named in `links`
    when it doesn't carry the default route.
- **One uplink switch per site (STR-436).** Routers with an uplink address of
  their own join one logical switch, `ls-uplink`, whose only link to the provider
  network is the localnet port `ln-uplink`.

  - A router without its own address gets an external switch to itself
    (`ls-ext-<router key>`). It holds the same address and MAC as other such
    routers, and two of those can't be on one switch. So a site without a range
    keeps one external switch per project.
  - A router that already has its own switch stays there when the site gets a
    range, and takes its new address there. Projects added later join
    `ls-uplink`. On a LAN the two layouts work side by side, also between projects.
    The next items move the existing routers. Removing the range puts every router
    back on its own switch.
  - Two options on each router on `ls-uplink` keep OVN from storing something for
    every pair of projects. `dynamic_neigh_routers=true` makes a router ask for
    another one's MAC address when it needs it.
    `always_learn_from_arp_request=false` stops it from storing the sender of
    every ARP request. A known neighbor that gets a new MAC address, such as a
    gateway that failed over, is still updated. In a lab with 32 projects, OVN
    stored 6 learned addresses with the second option, and 1,469 without it.
    `mac_binding_age_threshold=120` makes it forget a neighbor that it hasn't heard
    from for two minutes, and ask again.
  - `nat-addresses=router` on the switch ports makes the host that a floating IP
    moved to announce it. Without that, traffic kept going to the old host.
  - The switch has the role `uplink`, not `external`. Agents from before STR-436
    remove an `external` switch that they didn't plan, so this keeps the uplink
    working if such an agent becomes the network controller.
  - A logical switch named `ls-uplink` that Strato didn't create is an error on
    the networks that need it. Strato doesn't take it over.
- **Moving existing routers to the uplink switch (STR-439).** An operator starts
  it for a site, with `POST /api/sites/{id}/uplink-addresses/move` or from the
  uplink addresses on the Sites page. [Agents](../deployment/agents.md#moving-a-site-to-the-shared-uplink-switch)
  has the steps. The control plane counts the requests and sends the count as
  `uplink_move_attempt`. The network controller (`NetworkServiceLinux+UplinkMove.swift`)
  then does this for one router at a time, last in its pass over the topology:

  1. It leaves the router alone when the move would lose something an operator
     set on the old switch, such as an ACL or another VLAN tag, or when the router's
     uplink address doesn't answer now, because the result couldn't be checked.
  2. It notes which of the router's uplink and floating IP addresses answer an ARP
     probe from the provider bridge. The probes have no sender address, so no
     router stores anything from them.
  3. One OVSDB transaction moves the router's switch port from `ls-ext-<key>` to
     `ls-uplink` and marks the old switch as `checking`. The port, the router and
     its NAT rules stay the same rows.
  4. When the gateway host has applied that, the same addresses must answer. A
     floating IP whose VM has stopped since is left out. `cr-lrp-ext-<key>` being
     up isn't enough: it stays up when the localnet port names a network that no
     bridge carries.
  5. If they answer, the old switch goes. If they don't within 5 seconds, another
     transaction moves the port back, and no other router moves for this request.

  All progress is in the external IDs of the old switch. An agent that starts, or
  becomes the network controller, first finishes a router marked `checking`, with
  the same check. Until then the old switch is kept. The agent reports the result
  per network as `uplink_switch`.
- **At a BGP or peered site, routers move by themselves (STR-450).** Hosts announce
  only what is on `ls-uplink`, so a router on a switch of its own can't be reached
  from outside there. The network controller moves all of them with the same
  transaction, before it sets up what the hosts announce. A router moves only once
  the pass has given it an address of its own. The controller doesn't probe
  anything, because there is no working path to compare with. It still leaves a
  router alone that would lose something an operator set, or whose VLAN tag differs
  from the one of `ls-uplink`, and tries that one again in every pass. The site's
  uplink settings name the projects that aren't announced, with the reason.
- **Keeping VMs away from the hosts of a routed site (STR-444).** At a routed site
  the host's kernel forwards VM traffic, so a VM could connect to whatever
  listens on any of the site's hosts. The agent loads the nftables table
  `inet strato_uplink` before it opens that path, and doesn't open it when that
  fails.

  - The host drops everything that the site's address pools send to it, over any
    link. It still answers ping and neighbor discovery on the pool's gateway
    address, and accepts replies to connections that it opened itself. A VM on
    another host is stopped by the same rule, so no host needs a list of the
    others.
  - Two kinds of forwarded traffic count as reaching the host: connections that
    it redirects, such as ports published by Docker, and connections to a Linux
    bridge or `veth` device that isn't one of its uplinks, which is where
    containers are. If an uplink is such a device, name it in `[host_uplink]
    links`.
  - Packets from the provider bridge whose source isn't in the pools are dropped.
    From a subnet that its project announces (STR-448), replies pass. A connection
    that a VM opens from its private address doesn't.
  - Other tables stay as they are. nftables runs every table, and a drop in one is
    final, so Docker's, firewalld's or an operator's rules can't let through what
    this table drops.
  - The rules are also saved in `/var/lib/strato/uplink-firewall.nft`. The unit
    `strato-uplink-firewall.service`, which the agent adds, loads them before the
    host has a network, and again after `nftables.service` is reloaded or
    restarted. The agent also watches for changes and puts the rules back, which
    took under half a second in a slow lab VM. Without systemd, as in a container,
    the host has no rules between its start and the agent's.
  - An operator's rule that rewrites the source of VM traffic to the host's own
    address (masquerading) hides from the other hosts that a VM sent it. Don't
    masquerade the pools.
  - `nft list table inet strato_uplink` shows how many packets each rule dropped.
- **Gateway hosts (STR-438).** Traffic from VMs without a floating IP leaves
  through one host per project, the project's gateway. At a site with uplink
  settings and three or more usable gateway hosts, the network controller binds each
  project router to three of them in priority order (`GatewayChassisPlan`). OVN uses
  the first one it can reach. When that host fails, OVN moves the gateway to the
  next by itself, without the agent or the control plane.
  - **Two hosts.** OVN can't fail over between two. A host that has lost its tunnels
    to all other gateway hosts takes itself for the isolated one and isn't the
    gateway (`ha_chassis_group_is_active` in OVN), and with two hosts the survivor
    always looks like that. So at a site with two usable gateway hosts each router
    is bound to one of them, and the network controller's agent moves it
    (`GatewayHostWatch`):
    - The router `lr-gateway-probe` is bound to both hosts and carries no traffic.
      It makes OVN run BFD on the tunnel between them. The agent reads the result
      from Open vSwitch every second, and moves the gateways when the other host
      stops answering. They go back after that host has answered for a minute.
      After a failure of only the uplink that adds to the minute below, so the
      return takes about two minutes. Traffic isn't interrupted meanwhile.
    - Before it takes over at a LAN site, the agent asks on the outside network
      whether the router's address still answers. If it does, the other host has
      only lost its tunnels, and the gateway stays there. VMs on the network
      controller's host then have no way out until the tunnels work again. Routed
      sites have no such check, because their tunnels use the same links as the
      traffic.
    - On two KVM hosts, a power cut of the gateway host interrupted traffic for 5
      seconds. A normal shutdown took 8, because the host answers on the outside
      network for some seconds after its tunnels are gone.
    - The other host keeps its gateways when the network controller's host fails.
    - This needs the agent on the network controller's host to run. It doesn't need
      the control plane.
  - **Which hosts.** The control plane sends the hosts that can carry traffic now in
    `DesiredSiteUplink.gateway_hosts`. A host needs a working uplink, which its
    agent checks every 15 seconds, including the link of the network card. After a
    failure it has to work for a minute before the host is used again. Forcing an
    agent offline takes its host out, and after a resume the agent checks the
    uplink again first. An agent that is only disconnected changes nothing, because
    OVN runs without it. A host that is gone for good keeps its place until its
    agent is forced offline or deregistered.
    At a routed site the agent doesn't check the links yet. A host that loses all
    of them normally loses its tunnels too, and then OVN moves its gateways.
  - **Which order.** Each router ranks the hosts by a hash of its own key and the
    host's OVN name. That spreads the first choices. A host that joins or leaves
    moves only the projects that it takes or had, and gets the same ones back when
    it returns.
  - The network controller's host comes last. The OVN databases run there, and
    a host that has lost its connection to them can't take over a gateway. In a lab
    with OVN 26.03, a normal shutdown of that host would have cut its projects off
    until it was back. As the last choice, it takes nothing down with it. A site
    with two hosts therefore sends everything through the other one.
  - **A second failure** isn't covered until the first host is back or has been
    forced offline. Then two of three hosts are gone, and OVN's rule for two hosts
    applies to the last one, also when it was the gateway already. Force a host that
    stays down offline, so that the agent takes over from OVN.
  - Routers without an uplink address of their own share one address and MAC
    address, so they all use the same host. Set a range of uplink addresses to
    spread them.
  - When no host is usable, the gateways stay where they are.
  - Open connections break when a gateway moves, because OVN doesn't copy their
    state between hosts.
  - The uplink settings show each project's current gateway. OVN's northd writes it
    to the router port (`hosting-chassis`), and the network controller reports it
    as `ObservedNetworkState.gateway_chassis`.
  - An operator's own `Gateway_Chassis` rows are left alone.
  - A site without uplink settings still has one gateway, the network controller's
    host. Replacing a failed network controller is manual. Before you take that host
    down for maintenance, move the role to another host, or the gateways can't be
    changed.
- **Removing the uplink:** taking `[ovn_uplink]` out of the config and restarting
  the agent, at a site without uplink settings, tears down what it realized: SNAT
  and floating-IP rules, the default routes, the gateway router port, and the
  external switch. The uplink switch goes with the last router on it. Egress
  stops, and networks that ask for it report that no uplink is available. This
  waits a pass when the sync carries an outdated generation of a network on the
  same router.
  Two cases keep the live uplink instead: an invalid `external_cidr` (a typo must
  not cut traffic), and a gateway port bound to another chassis (the site's
  network controller moved to a host without an uplink, while the previous one
  still carries the traffic). A bridge or mapping that an agent from before STR-434
  added has no mark, so it stays. To remove them:

  ```bash
  ovs-vsctl get open_vswitch . external_ids:ovn-bridge-mappings
  # Only if physnet-strato:br-ex is the whole value; otherwise set it to the rest.
  ovs-vsctl remove open_vswitch . external_ids ovn-bridge-mappings
  # Only if nothing else uses the bridge. This cuts any NIC attached to it.
  ovs-vsctl del-br br-ex
  ```
- **Dual-stack egress:** networks are dual-stack by default, so a router port
  with a v6 prefix sends RAs carrying an IPv6 default route. That route needs a
  matching SNAT rule or it black-holes (issue #519), so an `externalAccess`
  network contributes **two** SNAT subnets — its v4 subnet and its v6 prefix —
  and the uplink takes an optional `external_cidr6`/`gateway6` pair: a second
  address on the same gateway router port, the IPv6 SNAT `external_ip`, and a
  `::/0` static route. The two families reconcile independently — each default
  route and SNAT rule is keyed by its own prefix — so a v4-only uplink stays a
  valid configuration. In that case the v6 SNAT rule is skipped with a warning
  rather than failing the reconcile, and IPv6 egress simply doesn't work; v4
  keeps working. `external_cidr` stays required either way, since the gateway
  port's MAC is derived from it. NAT66 over a ULA prefix is a pragmatic
  stopgap — GUA prefix delegation is the cleaner long-term answer.
- **No-egress isolation:** a project's `externalAccess=false` networks are keyed
  onto a separate `-internal` logical router with no uplink, so their guests
  provably have no route to the internet. Tradeoff: an egress and a no-egress
  network in the same project are on different routers and don't route to each
  other; per-network egress policy that preserves that east-west is a follow-up.

#### Reaching private subnets from outside

A project's router forwards from the uplink to its networks as well as the other
way, so a host outside can use a VM's private address once your own router knows
the way. A BGP site can [announce the subnet](#announcing-private-subnets-at-a-bgp-site).
At any other site, add a static route for the network's subnet with the network's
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
  subnet, so only one of them can be reached. Choose subnets that do not overlap
  for projects that need this. Generated IPv6 subnets are unique.

### Phase 2 — Multi-node single network within a site _(top priority)_ — **implemented (first cut)**

A single logical switch spanning hypervisors requires a **shared per-site NB**.
The per-agent-local-NB (Unix socket) model cannot express this.

**As built (issue #343):**

- **SwiftOVN TCP/SSL transport** landed upstream (`OVSDBEndpoint`:
  `unix:`/`tcp:`/`ssl:` connection strings); the agent pin was bumped past it.
- **NB authorship decision → agents, not the control plane.** The CP is a SaaS
  the agents dial out to through NAT — it cannot reach a customer site's NB
  over TCP, and the division of responsibility above says it is "an
  orchestrator, not an OVN participant". Refined split: **every** agent in a
  site connects to the shared NB (each binds its own VMs' logical switch
  ports), but **topology authority** — switch/router/SNAT reconciliation and
  teardown — runs only on one CP-designated **network controller** agent per
  site, so the shared, level-triggered-reconciled NB has a single topology
  writer. The CP tells each agent which role it has via
  `DesiredStateMessage.networksAuthoritative` (absent = true, matching older
  CPs where every agent owned its private NB). A non-authoritative agent never
  creates switches: a VM port whose switch doesn't exist yet fails and retries
  after the controller's next sync realizes it.
- **Site model:** `Site` rows group agents (`agents.site_id`, assigned via the
  enrollment's `siteId` or the sites API) and carry the
  `network_controller_agent_id` designation. `logical_networks.site_id` pins a
  network to a site; the scheduler filters placement to that site's agents
  (`VMPlacementRequirements.siteID`, derived from the VM's NICs' networks —
  networks pinned to different sites on one VM are rejected). Site-less agents
  and unpinned networks keep the legacy single-node behavior exactly.
- **Sync assembly:** the controller agent's sync carries every network
  referenced by any VM in the site plus all site-pinned networks
  (`networksAuthoritative=true`); other sited agents get an empty list and
  `false`. Mutation syncs for any site member also nudge the controller.
- **Agent config:** `ovn_northbound` (OVN connection string; default
  `unix:/var/run/ovn/ovnnb_db.sock`) is the NB counterpart of the existing
  `ovn_remote` SB setting. Both point at the site central
  (`tcp:<central-host>:6641/6642`) in a multi-node site. For `ssl:` endpoints
  the `[ovn_northbound_tls]` section carries the PKI material (CA, client
  cert/key, verification toggle, SNI hostname — the agent counterparts of
  ovn-nbctl's `-C`/`-c`/`-p`); it is rejected at load time unless the endpoint
  is actually `ssl:`, and the host preflight verifies the PEM files exist.
- **Per-site ovn-central deployment:** `deploy/ovn-central/` (compose +
  image: NB/SB/northd with plain-TCP listeners; TLS via `ovn-pki` is the
  operator upgrade path). Hypervisors run `ovn-controller` + OVS only.
- Underlay (Layer 0): LAN / customer-provided routability assumed, per plan.
- **Result:** one logical network spans a site's nodes over geneve.

- **Designation (issue #743):** the first OVN-capable node to join a site
  with no controller is designated automatically, at registration and at
  `POST /api/sites/:id/agents/:agentId`, so a single-node site needs no
  manual step. An existing designation is never displaced. A site that still
  ends up without one (only user-mode members, or an operator-cleared field)
  fails loudly instead of stalling: VM/sandbox placement fails the create
  operation, `POST /vms/:id/start` and pinning a network to a *populated*
  controller-less site answer `409`, all naming the `PUT /api/sites/:id` that
  fixes it. The last member of a site may drop its own designation by
  leaving or deregistering — with the site emptied there is no topology left
  to author.

- **Liveness and capability regression (issue #833):** a designation that
  *exists* reaches the same dead end far more often than a missing one — the
  controller is an ordinary hypervisor node that can crash, be drained, or
  re-register in user-mode or on a rolled-back pre-v4 binary, and nothing
  re-checked the bar it was designated under. `SiteNetworkAuthority.resolve`
  therefore also reports `.controllerUnavailable`, and every precondition goes
  through one `refusal` helper so the two "nothing would realize this" states
  are worded and handled alike: placement, `POST /vms/:id/start`, pinning a
  network to the site, attaching a floating IP, and attaching a security group
  (previously a silent no-op there). Two deliberate softenings:
  - **A grace window.** Liveness is judged on heartbeat age against
    `SITE_CONTROLLER_OFFLINE_GRACE_SECONDS` (default 300s), not the 60s
    `Agent.isOnline` threshold, so a node reboot keeps degrading to the
    existing 202-and-converge behavior instead of a wall of `409`s. A
    capability regression gets no grace — it never converges on its own.
  - **The host exemption.** When the unavailable controller *is* the
    workload's own host (the single-node site), the refusal is skipped: the
    workload and its topology author share a fate, the node is already visible
    as offline, and desired state may legitimately be set while it reboots.
    The cross-node stall this exists for is unaffected.

  Reporting, so the outage is visible before the first refusal: `SiteDetail`
  carries `networkControllerStatus` (heartbeat-derived, no grace) and
  `networkControllerIssue` (non-null exactly when work is being refused), the
  sites page renders both, the stale-agent sweep logs a warning naming the site,
  every replica exports `strato_site_network_controller_up` from the database on
  each maintenance tick, and registration re-validates a standing designation — handing the job back (so an eligible
  peer can claim it on its next registration) only when the site has another
  eligible member.

- **Handover fencing (STR-378):** a change of controller must not leave two
  effective topology writers, including a previous controller with a pass
  already in flight (paused, partitioned from the control plane, or just
  slow) that would otherwise tear down the successor's new objects from its
  older desired list. Each controller tenure has an **epoch**:
  `sites.network_controller_epoch`, advanced by a database trigger from one
  cluster-wide sequence whenever `network_controller_agent_id` changes, by
  whatever code path changes it, and never lowered. The controller's sync
  carries it (`DesiredStateMessage.network_controller_epoch`), read from the
  same row as the designation. The agent then:
  1. **claims** the epoch in the shared NB, in
     `NB_Global.external_ids["strato:network-controller-epoch"]`, with a
     compare-and-swap that never lowers a stored value. Finding a larger one
     means a successor has taken over: the pass writes no topology and reports
     its networks `blocked`. Failing to claim (NB unreachable) writes nothing
     and reports them failed, so a stuck handover is visible rather than an
     overlap.
  2. **fences** every topology write in the pass: each OVSDB transaction gets
     a `wait` asserting the NB still holds exactly this epoch, evaluated
     atomically with the writes (SwiftOVN's `OVSDBWriteFence`). Once the
     successor claims, everything the old controller still sends is rejected
     by ovsdb-server, deletions included, whatever it computed them from.
     Restart and reconnect need no special handling: the check is the
     server's, at commit time.

  Per-host work keeps its own ownership and is not fenced: this host's VM
  ports and their port-group membership, chassis service ports and
  resolvers. The network-wide rows a controller writes while attaching a
  VM (creating the logical switch, and its `DHCP_Options`) are fenced like
  the pass. A control plane that sends no epoch gets the old unfenced
  behavior. Epochs come from a sequence rather than a per-site counter so a
  site recreated against the same NB still outranks its predecessor; the
  flip side is that restoring the control-plane database from a backup can
  leave the NB holding a larger epoch than any site row, which shows up as
  every network `blocked` on the controller until the sequence is advanced
  past it and the controller re-designated.

Remaining in this phase: automatic controller failover. Fencing makes a
re-designation away from a *live* controller safe, but deciding *when* to
re-designate is still manual (`PUT /api/sites/:id`). Also geneve
verification on real multi-node hardware (recipe in
`deploy/ovn-central/README.md`).

### Phase 3 — Floating IPs + north-south advertisement — **implemented (first cut)**

- Control plane: external/floating **IP pool** in IPAM, `FloatingIP` model +
  association to a VM NIC, push `dnat_and_snat` into the site NB.
- Reachability: static routes first; then **OVN native dynamic routing + FRR**
  (as built: STR-443, which needs OVN 26.03).
- **Result:** customer-provided public IPs at a site, with BGP failover/ECMP.

**As built (issue #344):**

- **Control plane:** `FloatingIPPool` rows (external IPv4 CIDR, optional
  gateway exclusion, optional site pin, org/folder-scoped like sites; the name
  is unique within that owner, not deployment-wide — STR-105) and
  `FloatingIP` rows (pool + address + project, optional FK to a
  `VMNetworkInterface`; `SET NULL` on NIC delete, so removing a VM *detaches*
  rather than releases). `IPAMService.allocateFloatingIP` reuses the
  lowest-free v4 allocator under a per-pool advisory lock. API:
  `/api/floating-ip-pools` (site-style authz: system admin or org
  `manage_agents` to create, `floating_ip_pool#view/manage` after) and
  `/api/floating-ips` (network-style authz: project `create_floating_ip` to
  allocate; `floating_ip#read/update/delete`; `POST :id/attach` / `:id/detach`).
  Attach requires the NIC's network to have `externalAccess` (the NAT needs
  the router's uplink), matching pool/network site when the pool is pinned,
  one floating IP per NIC, and bumps the network `generation` so replayed
  syncs can't resurrect old NAT state.
- **Wire:** `DesiredNetworkState.floatingIPs: [DesiredFloatingIP]?` (optional,
  version-tolerant) — `externalIP`, `logicalIP`, plus `vmId`/`nicIndex` so the
  agent derives the NIC's logical switch port name itself. Assembly scopes
  floating IPs to the VMs whose topology the receiving agent authors (own VMs
  for a site-less agent; every site VM for the site's controller).
- **Agent:** `NetworkReconciler.plan` turns each attachment into a
  `dnat_and_snat` rule on the network's router (gated on `externalAccess`, so
  an isolated `-internal` router never grows an uplink), keyed for
  observe/teardown by `(router, externalIP)` — re-attachment re-points
  `logical_ip` in place. Rules carry `logical_port` (`vm-<id>[-n]`) and a
  derived `external_mac` (`02:01:` + the floating address), making the NAT
  **distributed**: the VM's own chassis handles the floating IP and answers
  external ARP, no gateway-chassis hairpin. The gateway port and its
  hosts matter only for subnet SNAT.
- **Reachability:** static routes to the uplink address need no BGP and work on
  any OVN. At a BGP site every host announces its own addresses, see
  [above](#what-each-host-of-a-routed-site-announces). The first version put
  OVN's dynamic routing on each project's router (`[ovn_dynamic_routing]`). It
  announced everything from the gateway's host, needed a VRF, and never got a BGP
  session (STR-383). STR-443 removed it.
- **Version floor:** the agent image and `deploy/ovn-central` moved from
  Ubuntu noble (OVN 24.03) to 26.04 LTS (OVN 26.03).
- Remaining in this phase: floating IPs are IPv4-only (like IPAM generally);
  no floating-IP quota; UI. Static routes were verified on one host on
  2026-12-22.

### Phase 4 — CP-hosted ingress ("public IP as a service" / CDN)

- SaaS edge nodes + **dial-out reverse-proxy** tunnels; L7/L4 tier first.
- Reuse the floating-IP/NAT path (edge → site gateway → OVN DNAT).
- Later: L3 elastic public IPs (BGP/anycast) and multi-PoP caching.
- **Result:** any internal VM gets a public endpoint with zero customer network
  config.

### Phase 5 — Inter-site L3 + Strato-owned underlay _(future)_

- **BGP between site gateways** for L3 inter-site routing (not OVN-IC).
- **Strato-owned multi-site underlay** (managed WireGuard mesh) instead of
  customer-provided routability.
- L2 stretch as an opt-in special case if a concrete need appears.

## Known gaps / dependencies

- **SwiftOVN model coverage is now largely complete** — `Gateway_Chassis`,
  `HA_Chassis`/`HA_Chassis_Group`, `Logical_Router_Static_Route`, `Port_Group`,
  the `dynamic-routing*` router/router-port fields, and TCP/SSL transport have
  all landed and are consumed by the agent. Its `createBridge` gained
  `ovs-vsctl add-br` semantics (bridge-named internal `Port`/`Interface` pair,
  so the Linux netdev materializes — issue #371); the agent's
  `ensureBridgeLocalPort` still runs as a repair path for bridges created by
  older agents.
- **Agent image** ships the chassis side only (`ovn-host` + OVS, plus an
  unconfigured `frr` for BGP advertisement); the NB/SB/northd central is the
  separate per-site `deploy/ovn-central/` unit.
- **OVN version floor** for dynamic routing (26.03) — met since the images moved to
  Ubuntu 26.04, but still experimental upstream.
- **Dual-stack IPAM** — networks default to a generated ULA /64 alongside their
  IPv4 subnet, and each NIC carries one address row per family. IPv6 is
  allocated, delivered (RA + DHCPv6), and realized; what remains open is
  IPv6-specific L3 work such as external egress.
- **OVN stops sending router advertisements** when a router's NAT rules or load
  balancers change (STR-412). `ovn-northd` 26.03.0 to 26.03.3 and 26.09.0 then drop
  the `ipv6_ra_*` options of all the router's ports from the southbound database, and
  running guests would lose their IPv6 default route up to 18 hours later. On every
  pass, the network controller compares the southbound `Port_Binding` rows with the
  router ports that should advertise. If the options are missing, it changes
  `strato-ra-refresh` in the `external_ids` of one port, which makes `ovn-northd`
  write them again for all. So a gap lasts five minutes at most. Remove this once the
  oldest supported OVN has the upstream fix (`476ddc10a`), expected in 26.03.4 and
  26.09.1.
- **The metadata service is verified on one hypervisor only.** On 2026-12-22 an
  Ubuntu 24.04 guest on an Ubuntu 26.04 host (OVN 26.03) booted through the
  NoCloud path and read the EC2-style tree over the OVN localport, on both
  `169.254.169.254` and `[fd00:ec2::254]`. The listener was bound inside
  `strato-md-<network>`, missing, wrong and expired tokens got `401`, and every
  packet the guest received from it carried TTL 1, the SYN/ACK included. Several
  chassis serving one network, and a host reboot, are still untested. A chassis
  whose namespace failed to converge (the reboot/tmpfs case above) still gives
  a guest a route to a black hole, which now shows up as a hung probe rather
  than a refused connection — that is the failure mode to watch for when
  rolling this out. The same namespace now also holds the network's resolver
  (STR-40), so a convergence failure there costs both services at once.
- **cloud-init's Ec2 datasource can complete the handshake, but the EC2 tree is
  still partial.** The listener speaks EC2's header names deliberately
  ([ADR 0006](../adr/0006-imds-session-auth.md)), so a guest that probes
  `/latest/meta-data/instance-id` gets an answer and `/latest/user-data` carries
  the same rendered bytes as a full seed ISO. The rest of the EC2 tree is 404
  until STR-65 renders it. A VM created with `metadataSource: imds` keeps
  `meta-data` and `network-config` on its ISO, and an `#include` of
  `/latest/nocloud/<per-VM capability>/user-data` instead of the guest's user
  data. The source-bound capability is the
  authentication stock NoCloud can send; ordinary `/latest/*` reads still
  require IMDSv2. New x86_64 QEMU VMs default to `metadataSource: imds`;
  ARM64 QEMU and Firecracker VMs default to `iso`, and existing VMs retain the
  source persisted at creation. `iso` remains an explicit compatibility option.
  `datasource_list` still puts NoCloud ahead of Ec2.
- **A downgrade below wire v37 strips a network's resolver addresses** from its
  localport and reverts the DHCP row in the same sync, so guests are told to use
  the network's configured servers again at their next lease (within one
  `lease_time`). That is a consistent rollback rather than a half-state, and it
  is deliberate: the localport's opinionless guard protects the port from being
  *deleted* when a sync says nothing about either service, not from having one
  service's addresses removed. On a network without external access those
  configured servers are unreachable, so such a network loses external
  resolution again on rollback — which is the pre-STR-40 behaviour, not a new
  fault.
- **STR-53 landed on renderer-level verification only.** The entry it replaced
  gated it on STR-49 being verified against a live deployment first, for the
  black-hole reason above. What was actually verified is that the generated
  `network-config` renders correctly through all five of cloud-init's renderers
  (`netplan`, `eni`, `network-manager`, `sysconfig`, `networkd`) and that the
  resulting routes install in the kernel — strong evidence about the *guest*
  half, and what caught the gateway-less `KeyError`, but silent on whether the
  per-chassis namespace converges and binds on real hardware. A boot test on
  Ubuntu 24.04/26.04, Debian 13, Fedora, and Rocky is still owed.
- **STR-54's carve-out is verified for a managed NIC on one host.** On
  2026-12-22 a guest whose only security group had no rules could not ping its
  gateway, but still reached the metadata service on both addresses. So
  `allow-related` on `from-lport` is enough for the reply, without a standing
  `to-lport` allow. Turning off `metadataEnabled` for that VM then made both
  addresses time out, and turning it back on restored them.
- **Downgrading an agent below wire v27 leaks its metadata namespaces.** A
  pre-STR-49 agent has no concept of `strato-md-*` namespaces or `mdp*` ports, so
  it neither converges nor removes them — the mirror of the localport's nil
  protection, which is handled on the control-plane side but has no agent-side
  equivalent. Sweep by hand after a rollback:
  `ovs-vsctl --columns=name find Interface external_ids:strato-role=metadata`,
  then `ovs-vsctl del-port <name>` and `ip netns del strato-md-<uuid>`.
- **Name resolution** is a separate track: see [dns](./dns.md). What exists on
  this substrate today is DHCP option delivery only (`dns_servers` /
  `domain_name` → OVN `DHCP_Options`), plus the OVN `DNS` table (STR-39) and a
  per-network link-local CoreDNS (STR-40). `dns_servers` are the resolver's
  upstream forwarders on a network with the resolver enabled.

## References

- Agent OVN driver: `agent/Sources/StratoAgentRuntime/NetworkServiceLinux.swift`
- Chassis bootstrap: `agent/Sources/StratoAgentCore/OVNChassisBootstrap.swift`,
  `AgentConfig.swift`
- Network orchestration: `agent/Sources/StratoAgentRuntime/NetworkOrchestrator.swift`
- Control-plane model: `control-plane/Sources/App/Models/LogicalNetwork.swift`,
  `VMNetworkInterface.swift`
- IPAM: `control-plane/Sources/App/Services/IPAMService.swift`
- Wire protocol: `shared/Sources/StratoShared/VMSpec.swift` (`NetworkSpec`),
  `WebSocketProtocol.swift`
- SwiftOVN: <https://github.com/samcat116/swift-ovn>
- OVN dynamic routing:
  <https://docs.ovn.org/en/latest/topics/dynamic-routing/architecture.html>
