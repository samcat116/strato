# DNS

Strato resolves names from **one control-plane-owned record model**: zones,
attachments to networks, VM hostnames, and authored records. This page describes
that model, how a zone's record set is assembled, and the three places it is
realized: the OVN `DNS` table, a per-network CoreDNS resolver on each
hypervisor, and an optional CoreDNS beside the control plane for clients outside
the overlay.

| Layer | Answers | Where |
| --- | --- | --- |
| OVN `DNS` table | A, AAAA, PTR for attached zones | In the datapath, by `ovn-controller` |
| Per-network resolver | All record types; forwards everything else | CoreDNS on each hypervisor, on a link-local address |
| Outside DNS (off by default) | Zones an administrator turned on | CoreDNS beside the control plane |

The first two compose without the guest knowing. OVN intercepts UDP/53 whatever
the destination address and answers what it has; misses and all TCP pass through
to the resolver. Public names in public DNS providers are not published.

## Why the control plane owns the record model

The control plane owns IPAM, so it is the only component that knows every
name-to-address mapping in the deployment. An agent knows only its own VMs. The
record model is therefore a control-plane concern, and realization is a driver.

## The model

### Zones

A `DNSZone` is an arbitrarily named, project-owned resource.

| Field | Notes |
|---|---|
| `name` | An FQDN such as `acme.internal` or `corp.example.com`. Lowercased, no trailing dot. |
| `project_id` | The owner. Unique on `(project_id, name)`. |
| `inbound_enabled` | Whether clients outside the overlay may resolve the zone. Unique on `name` among the zones that are on. |
| `description`, `created_by_id`, timestamps | |

- **Names are not limited to `.internal`.** A tenant may serve
  `corp.example.com` internally.
- **Uniqueness is per project.** Two tenants may both serve `corp.example.com`
  without seeing each other's records.

### Attachment to networks

`DNSZoneNetwork` is a many-to-many join between zones and logical networks.
Attaching a zone to a network means that workloads on the network can resolve
the zone.

`LogicalNetwork.primaryDNSZone` (nullable) is the one zone that the network's
VMs **register into**. It must be one of the network's attached zones. A network
with attachments but no primary resolves those zones without registering into
them.

Detaching is refused while the zone is the network's primary, and deleting a
zone is refused while it has any attachment.

### Hostnames

`VM.hostname` is a nullable RFC 1123 label, defaulted at create time from a
slugified `VM.name`. It is stored, not derived on read, so renaming a VM does not
move its records, and operators can pick names a slug cannot produce.

The guest configures itself under the same label: it reaches the agent in
`DesiredVMState.metadata.hostname` and becomes the seed's `local-hostname` (see
[agent](./agent.md)). Nothing fabricates a hostname for a VM that has none.

A hostname must be unique within each zone the VM registers into:

- **Creation defaults** get a numeric suffix on collision (`web-server`,
  `web-server-2`).
- **Explicit hostnames**, on create or update, answer `409` on a collision.
- **Making a zone a network's primary** registers every VM already on the
  network, so it is refused when those VMs would collide.

### Records

`DNSRecord` holds user-authored entries: `zone_id`, `name` (relative to the zone,
`@` for the apex), `type`, `value`, `ttl`, `view`.

- **Types:** `A`, `AAAA`, `CNAME`, `TXT`, `SRV`, `PTR`. OVN realizes A, AAAA, and
  PTR; the resolver realizes all of them.
- **`view`** is `internal`, `external`, or `both` (default). Records with the
  `external` view are left out of the zones exported for outside clients.
- **Limits.** A zone holds at most `DNSZone.maxRecordsPerZone` records. Names are
  limited to 253 characters (`DNSName.maxNameLength`), and a record's `value` is
  bounded by its type in `DNSZoneService.validatedValue`. The columns carry
  `CHECK` constraints as a backstop.

## How resolver settings reach a guest

`LogicalNetwork.dnsServers` and `domainName` reach the guest on the path that
addresses its NIC:

- **DHCP NICs** get them as OVN `DHCP_Options` (`dns_server` plus
  `domain_name`/`domain_search`, `agent/Sources/StratoAgentCore/DHCPOptions.swift`).
- **Statically addressed NICs** get them as the `nameservers` block of the
  cloud-init network-config (`CloudInitProvisioner.networkConfigYAML`).

With the network's resolver on, both paths carry the resolver's link-local
address, and `dnsServers` are the resolver's upstream forwarders. With it off,
guests get `dnsServers` directly. The API and UI say which reading applies.

`domainName` is held to the same grammar as a zone name
(`DNSName.normalizedZoneName`). Both destinations are structured documents, so
an unvalidated domain would edit the structure around it.

### The search domain follows the primary zone

A search domain is guest-side configuration, so without one a guest resolves
`alpha.corp.internal` but not `alpha`. `domainName` therefore follows the primary
zone while the operator has not set it:

- promoting a zone sets the search domain to the zone's name;
- re-pointing the primary, or renaming its zone, moves it;
- clearing the primary clears it.

Once an operator sets a `domainName`, including in the request that sets the
primary zone, it stops following. The rule is
`DNSZoneService.searchDomainFollowingPrimaryZone`, called from
`DNSController.attachNetwork` (with `primary: true`),
`NetworkController.updateNetwork`, and `DNSController.updateZone`.

### When guests will not reach the resolver

In three states a network's guests are handed `dnsServers` directly while a zone
is attached: the network's resolver is off, its site cannot run one, or it has no
resolver address yet. The guest then never asks the resolver, and the failure
looks like an ordinary NXDOMAIN.

`ResolverCapability.zoneResolutionWarning` names the state and its remedy. It is
on the network (`NetworkResponse.zoneResolutionWarning`) and on every
zone-attachment entry (`DNSZoneNetworkResponse.zoneResolutionWarning`), so the
attach response itself reports it. It is nil for a network with no attached zone.

## Assembly: derived ∪ authored

A zone's record set is computed on demand and never stored
(`DNSZoneAssembler`). Desired-state polls ask PostgreSQL for a fingerprint of the
zone first. A replica keeps the contents that it last built in memory, and builds
them again only when the fingerprint has changed (`DesiredDNSZoneCache`).

**Derived**, for every VM on a network whose primary zone is this zone:

- `<hostname>.<zone>` → all its allocated addresses, as an `A` entry and an
  `AAAA` entry;
- the matching `PTR` at the `in-addr.arpa` / `ip6.arpa` name.

A VM with NICs on two networks that share a primary zone publishes both NICs'
addresses under one name. Sandboxes and Apple NAT interfaces get no derived
records.

**Authored**: the `DNSRecord` rows.

### The output shape

`AssembledDNSRecord` is `(name, type, values, ttl, view, origin)`, one entry per
`(name, type)`. Keeping the address family in `type` lets both drivers consume
the same output: the OVN driver joins a name's `A` and `AAAA` values into one
space-separated string, and a zone file keeps them apart.

TTL and view are properties of the RRset (RFC 2181 §5.2). The write path refuses
a record whose TTL or view disagrees with the set it joins, and editing a TTL or
view applies to the whole set. If stored rows disagree anyway, assembly takes the
lowest TTL and the narrowest view.

### Where reverse records live

Derived PTRs are emitted into the forward zone's record set, under names like
`20.1.168.192.in-addr.arpa` that are not beneath the zone's own name. The OVN
`DNS` table is a flat name-to-value map, so that is no problem there. The CoreDNS
drivers filter PTRs out of the forward zone file and group them into synthesized
reverse zones.

::: warning Hand-made reverse zones
`2.0.192.in-addr.arpa` is a legal zone name, so an operator can create one and
author PTRs in it. Both drivers pool those with the derived PTRs, and on a
collision the derived one wins. The write-time conflict check does not warn when
a hand-made reverse zone shadows a derived PTR.
:::

### Conflict handling

An authored record that collides with a derived one is rejected at write time.
CNAME exclusivity (RFC 1034 §3.6.2) is enforced against both tiers.

The assembler prefers the derived record on a collision, which covers the race
the write-time check cannot close (a VM created between check and write).

## API, authorization, CLI

`/api/dns-zones` has zone CRUD, plus per zone:

| Path | Purpose |
| --- | --- |
| `…/{id}/records` | Authored records |
| `…/{id}/networks` | Attachments |
| `…/{id}/recordset` | The assembled record set, as drivers consume it |
| `…/{id}/inbound` | The outside-clients setting; system administrators only |

`dns_zone` and `dns_record` are Cedar resource types with `dns:*` actions
(`read`, `list`, `create`, `update`, `delete`, `attach`, `detach`). A zone's
container is its project. A record's container is its zone, so delegating a zone
carries its records.

Attaching a zone to a network also requires `update` on the network, because it
changes what that network's workloads resolve. Attaching as primary also writes
the network's search domain.

### Manage DNS from the CLI

Use `strato dns zone list` to find the zone ID and `strato dns record list <zone-id>`
for authored record IDs. These examples use shell variables for the IDs.

```bash
strato dns zone update "$zone" --description "Internal services"
strato dns record get "$zone" "$record" -o json
strato dns record update "$zone" "$record" --value 192.0.2.5 --ttl 300
strato network update "$network" --primary-dns-zone "$zone"
```

Changing a record's TTL or `--view` updates every record with the same name
and type. Renaming a zone with `--name` moves all its records. The zone must
already be attached before it can become primary. To avoid overwriting a
concurrent change, pass `--expected-primary-dns-zone "$old_zone"` when setting
or clearing the primary zone.

Repeat `--dns-server` to set the upstream forwarders for a network's
resolver. With `--no-resolver`, guests receive those addresses directly
over DHCP. Use `--clear-dns-servers` on update to remove all entries.

## Realizing a zone into OVN

Each zone attached to a network becomes one row in the OVN northbound `DNS`
table, referenced from `Logical_Switch.dns_records` on every attached network's
switch. `ovn-controller` answers from those rows in the datapath, so there is no
process to run or make highly available.

- **Records ride the sync, not the VM spec.** `DesiredStateMessage.dnsZones`
  carries them, and the level-triggered network reconcile converges the rows.
  DNS edits do not advance VM generations.
- **The topology authority writes the rows.** `Logical_Switch.dns_records` is
  switch-scoped topology, so only the site's network controller writes it.
  `DesiredStateAssembler` scopes which zones an agent is sent, and assembles
  each zone's records fleet-wide. An agent that neither writes topology for an
  attached network nor runs a NIC on one is sent nil, never `[]`.
- **Doorbells.** Creating or deleting a VM nudges the site's network controller
  as well as the VM's own agent. Edits to records, attachments, zone names, and
  hostnames wake the hosts of every network of the zone, in all its sites. Each
  ring is a latency optimization; the agent's periodic fetch is the backstop.

On the agent (`agent/Sources/StratoAgentCore/DNSZoneRealization.swift`):

- **Ownership** is `(strato-managed, dns-zone-id)` in `external_ids`, never the
  row's contents or the zone name. An operator's own rows in the shared `DNS`
  table are never adopted, rewritten, or removed.
- **Only A, AAAA, and PTR are realized.** CNAME, TXT, and SRV produce a non-fatal
  diagnostic. Values are re-validated against their type, because the whole zone
  is one OVSDB row.
- **An unchanged zone costs no OVSDB transaction.** The control plane's
  `recordsHash` is stamped on the row and compared on the next sync. The
  flattened records are compared too, so a hand-edited row still heals.
- **Teardown** removes managed rows that are no longer desired. Deleting a `DNS`
  row removes it from every switch, because `dns_records` is a weak reference
  set.

## Realizing a zone into CoreDNS

Each network can have a resolver of its own (`resolverEnabled`). It serves the
full record vocabulary and forwards everything else through the hypervisor's
egress, so a guest on a network without external access can resolve public names.
OVN alone cannot do that: it only intercepts, and a miss goes to whatever
`dns_server` the guest has.

### Where it runs

The resolver runs **in the host network namespace**, on an OVN `localport` of
its own, `lsp-<network-uuid>-resolver`. See
[networking](./networking.md#link-local-services). A process in the host
namespace can forward through the hypervisor's routes and NAT; a per-network
namespace has only link-local addresses and no egress.

- **Addresses.** Each network has its own pair, derived from one index that the
  control plane allocates fleet-wide (`ResolverAddressAllocator`, column
  `resolver_index`): `169.254.<hi>.<lo>` and `fd00:ec2:1::<index>`, computed by
  `NetworkResolverEndpoint`. Allocation is sequential. `169.254.169.254` and
  `169.254.169.253` are never allocated.
- **Reply routing.** Each resolver port has its own routing table
  (`20000 + index`) with a default route out that port, and an
  `ip rule from <resolver-address> lookup <table>`. The rule is deleted before it
  is added, so reconciles do not stack duplicates, and is removed before the OVS
  port.
- **Fencing.** On the interface, forwarding is off for both families,
  `rp_filter` is loose, `arp_ignore=1` and `arp_announce=2` stop the host
  answering ARP there for its other addresses, and `accept_ra=0` keeps guests'
  router advertisements out of the host's routing table. An ingress `tc` policer
  caps guest packets at `[resolver] rate_limit_pps` (default 1024).
  `ResolverHostPortPlanTests` asserts these. Open vSwitch removes the policer when
  it restarts or when the port's link changes, so each reconcile puts back a
  missing one. A port never goes down for want of its policer.
- **Host `rp_filter`.** The kernel uses the larger of `conf.all.rp_filter` and
  the interface's value, so a host with `net.ipv4.conf.all.rp_filter=1` drops
  every guest query. `HostPreflight` reports that as an advisory check and does
  not change it.
- **MAC address.** OVN tells guests a fixed address for the port (`02:03:…`), and
  the host drops what they send if the interface has another one. udev gives new
  interfaces an address of its own, sometimes after the agent's setup. The address
  is therefore also in the port's `mac` setting, and Open vSwitch puts it back
  when something changes it.
- **Repair.** Each sync compares the host's addresses, MAC address, rules, and default
  routes with what the port was built for (`ResolverHostNetwork`) and runs the whole
  setup again if anything is missing. This covers a host restart, after which
  the OVS port returns with a new, unconfigured interface.

### What the agent renders

`CoreDNSZoneRenderer` is pure and golden-file tested. It produces **one
host-wide `Corefile`** with a server block per network, bound to that network's
address pair, plus one zone file per zone under
`<config_dir>/zones/<network-uuid>/`. Zone files are per network because two
networks may hold a zone of the same name with different contents. Per block:

- **One forward zone file per attached zone**, with a synthesized SOA and NS that
  point at `ns.strato.invalid.`, outside every zone, so they cannot collide with
  a tenant's records.
- **Synthesized reverse zones.** PTRs are grouped at the `/24` (`in-addr.arpa`)
  and `/64` (`ip6.arpa`) boundary derived from the PTR name.
- **A catch-all `.` block** with `forward . <upstreams>`, `cache`, and `errors`.

The renderer refuses to emit, with a logged diagnostic: a `CNAME` beside other
data at the same owner, a TXT value containing a quote or backslash, and any
value that fails its type's shape check. One bad line would cost the whole zone.

A zone's serial derives from its content digest: the control plane's
`recordsHash` for a forward zone, a locally computed one for a reverse zone. It
is not monotonic, and nothing transfers these zones.

### What travels, and what gates it

- **`DesiredDNSRecord.ttl`** is folded into `recordsHash`.
- **Zone delivery.** A zone is sent to any agent that writes topology for an
  attached network or runs a local NIC on one. The agent decides from
  `networksAuthoritative` whether it also writes the OVN rows.
- **Site-wide capability.** The control plane withholds `resolverEnabled` unless
  every agent registered to the site reports
  `AgentRegisterMessage.resolverCapable`. The DHCP option is one row per network,
  while the process runs per host, so one host without CoreDNS would break
  resolution for VMs placed there. Offline agents count, with their last report
  however old it is: a host that falls silent takes nothing from its neighbors.

### Forwarding

A miss on the network's zones is forwarded to the upstreams in
`LogicalNetwork.dnsServers`, through the hypervisor's routes and NAT. For an
IPv6-only network at a site with NAT64, the resolver also makes AAAA answers for
names that only have IPv4. See [NAT64](./networking.md#nat64).

::: warning Empty upstream list
With no `dnsServers`, the resolver renders no `forward`: it answers its zones
and fails everything else with `SERVFAIL`. Strato does not substitute a public
default.
:::

### Degradation

If CoreDNS stops, OVN keeps answering A, AAAA, and PTR from its own table, so
internal names still resolve and external ones do not. One process serves every
network on the host, so that degradation is host-wide.

The supervisor restarts an exited CoreDNS with exponential backoff capped at a
minute, and reports a crash loop after three consecutive failures. A record edit
needs no restart: the `file` plugin watches its zone files and the Corefile
carries `reload`.

CoreDNS goes on answering while the agent restarts or updates itself. If no agent
comes back, it stops after 30 minutes, so that it doesn't answer with old names.
See [the agent's side](./agent.md#per-network-resolver).

### Reachability

- **Security groups.** The site-wide drop group carries non-overridable egress
  allows to the resolver address space on udp/53 and tcp/53. See
  [the implicit link-local allows](./networking.md#the-implicit-link-local-allows).
- **Routes.** The resolver address is in no subnet, so guests get an on-link
  route: DHCP option 121 for IPv4, and the NoCloud `network-config` for
  statically addressed NICs and all IPv6. See
  [how guests reach the addresses](./networking.md#how-guests-reach-the-addresses).

## Resolving a zone from outside

A CoreDNS beside the control plane serves the zones that are turned on, from
files an exporter writes, and gives clients the VMs' private addresses. It is off
by default. [Docker Compose](../deployment/docker-compose.md#resolving-names-from-outside)
and [Kubernetes](../deployment/kubernetes.md#resolving-names-from-outside) have
the settings, [Resolving names from outside](../deployment/outside-dns.md) the
client side.

### Turning a zone on

A system administrator changes it with `PUT /api/dns-zones/{id}/inbound`, or
`strato dns zone inbound enable` and `disable`. The permission is
`platform:manageInboundDNS` on the platform, not a `dns:*` action on the zone,
because outside clients share one namespace across every organization.

- **One owner per name.** Turning a zone on is refused with `409` while another
  project's zone is on under the same name, or under a parent or child of it.
  `DNSZoneService.assertInboundNameAvailable` decides under a deployment-wide
  advisory lock, and a partial unique index backs it for identical names.
- **No renames while on.**
- **A warning for unreachable VMs.** `inboundWarning` on the zone names the
  networks that register into it and have no external access.

Each change is recorded as a `dns.inbound_enabled` or `dns.inbound_disabled`
audit event.

### Exporting the zones

```text
zone, record or VM changes
        |  agent:doorbell (Valkey)
control plane   GET /dns-export/zones, held open
        |  200 with every exported zone file, or 304
App dns-export
        |  <zone>.zone, written whole and renamed into place
CoreDNS   auto plugin
```

`App dns-export --control-plane-url <url> --directory <dir>` is the control
plane's own binary, started without a database or Valkey connection. With
`--once` it fills the directory and exits, for an init container.

- **Event driven.** A request whose `If-None-Match` is current parks until the
  desired-state doorbell rings or its hold window ends in `304`. One request
  renders at most once a second.
- **One secret.** Both sides are given `DNS_EXPORT_TOKEN`. The endpoint answers
  `404` when it is not set on the control plane. The token reads every zone that
  is on, so keep the endpoint off public listeners.
- **What is exported.** Every zone with `inboundEnabled`, without the records in
  the `external` view, and the reverse zones for the addresses in them. The zone
  files come from `DNSZoneFileRenderer`, which the hypervisors' resolvers use
  too.
- **Serials.** `dns_zone_serials` keeps each zone's serial and a hash of its
  contents. A changed hash sets the serial to the larger of the old one plus one
  and the current time. Rows outlive a zone that is turned off but lose the
  hash, so turning it on again gives it a higher serial. An advisory lock makes
  replicas take turns.
- **Restoring the database** brings back older serials, and DNS servers ignore a
  zone whose serial went down. The exporter compares each zone with the file it
  has already written. When a serial went back, or is the same with other
  contents, it requests the zones again with `?serialsAbove=<serial>`, and the
  control plane moves them past it. An exporter that starts with an empty
  directory has nothing to compare: if its secondaries have seen later serials,
  change any record in the zone after the restore.
- **When the control plane is down** the files stay as they are and CoreDNS keeps
  answering. `strato_dns_export_last_success_timestamp_seconds` shows how old
  they may be.

## References

- Models: `control-plane/Sources/App/Models/DNSZone.swift`,
  `DNSZoneNetwork.swift`, `DNSRecord.swift`, `DNSName.swift`
- Assembly: `control-plane/Sources/App/Services/DNSZoneAssembler.swift`
- Write rules: `control-plane/Sources/App/Services/DNSZoneService.swift`
- API: `control-plane/Sources/App/Controllers/DNSController.swift`
- Sync assembly: `DesiredStateAssembler.desiredDNSZones`; wire types in
  `shared/Sources/StratoShared/ReconciliationProtocol.swift`
- OVN realization: `agent/Sources/StratoAgentCore/DNSZoneRealization.swift`
- CoreDNS realization: `agent/Sources/StratoAgentCore/CoreDNSZoneRenderer.swift`,
  `ResolverSupervisionPolicy.swift`, `ResolverSupervisor.swift`
- Zone file text, for both CoreDNS servers:
  `shared/Sources/StratoShared/DNSZoneFileRenderer.swift`
- Outside export: `control-plane/Sources/App/Services/DNSZoneExport.swift`,
  `Controllers/DNSZoneExportController.swift`, `Services/DNSZoneExporter.swift`,
  `Commands/DNSExportCommand.swift`
- Addresses: `shared/Sources/StratoShared/NetworkResolverEndpoint.swift`;
  allocation in `control-plane/Sources/App/Services/ResolverAddressAllocator.swift`
- Host port: `agent/Sources/StratoAgentCore/ResolverHostPortPlan.swift`
- [Networking](./networking.md), [IAM](./iam.md)
