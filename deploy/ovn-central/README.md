# Per-site OVN central

One OVN control cluster (northbound DB, southbound DB, `ovn-northd`) per
**site** (availability zone). It lets a single logical network span several
hypervisors: all of a site's agents share this northbound DB, and their
`ovn-controller`s form geneve tunnels between the chassis registered in the
shared southbound DB. See the
[networking architecture](../../docs/architecture/networking.md#sites-and-topology-authority).

## Running it

Run it on one host per site that every hypervisor in the site can reach:

```sh
cd deploy/ovn-central
docker compose up -d --build
```

The container uses host networking and listens on plain TCP: `6641`
(northbound) and `6642` (southbound). The image is Ubuntu 26.04 (OVN 26.03).

Plain TCP assumes that the site network is trusted. Otherwise, issue certificates
with `ovn-pki` and switch the remotes to `ssl:`. On the agent, point
`ovn_northbound` at the `ssl:` endpoint and put the PKI material in
`[ovn_northbound_tls]` (the counterparts of `ovn-nbctl`'s `-C`/`-c`/`-p`):

```toml
ovn_northbound = "ssl:<central-host>:6641"

[ovn_northbound_tls]
ca_cert = "/etc/strato/pki/cacert.pem"
client_cert = "/etc/strato/pki/agent-cert.pem"
client_key = "/etc/strato/pki/agent-privkey.pem"
```

## Pointing the site's hypervisors at it

On **every** agent in the site, in `config.toml`:

```toml
network_mode = "ovn"
# southbound, consumed by ovn-controller (chassis bootstrap writes it to OVS)
ovn_remote = "tcp:<central-host>:6642"
# northbound, consumed by the Strato agent itself (VM ports, topology)
ovn_northbound = "tcp:<central-host>:6641"
```

Each hypervisor runs `ovn-controller` and Open vSwitch locally (`ovn-host` and
`openvswitch-switch`). It must **not** run its own `ovn-central`.

The host that runs ovn-central can also be a hypervisor. Its agent uses the same
`tcp:` endpoints, or the local unix sockets.

## Control-plane side

1. Create a site (`POST /api/sites`) and enroll the agents into it, with `siteId`
   on each enrollment.
2. Check the site's **network controller**, the single writer of this NB's
   topology. The first OVN-capable agent to join the site is designated
   automatically. To choose another, use `PUT /api/sites/:id` with
   `networkControllerAgentId`. Without a usable controller, VM placement and
   starts at the site are refused.
3. Create networks at the site (`POST /api/networks` with `siteId`). The
   scheduler keeps their VMs on the site's hosts.

## Verifying the site fabric

With two agents in the site and a VM on each, on either hypervisor:

```sh
# both chassis registered in the shared SB
ovn-sbctl --db=tcp:<central-host>:6642 show
# geneve tunnel ports to each peer chassis
ovs-vsctl show | grep -A3 geneve
# one logical switch, ports from both hosts
ovn-nbctl --db=tcp:<central-host>:6641 show
```

Then ping between the two VMs on the same logical network. That traffic crosses
the geneve tunnel.

## Established connections and security group revocation

OVN 26.03.0–26.03.2 has an ACL-tier bug affecting established connections
([#1657](https://github.com/samcat116/strato/issues/1657)). When an allow rule is
removed and the remaining ACLs deny that traffic, new connections are blocked,
but an existing connection can continue to pass some packets. Retransmits can
keep a TCP session usable. A successful rule update or a failed new connection
is not proof that an existing connection was revoked.

The fix is in the **central `ovn-northd` process**, not the version of
`ovn-controller` on a hypervisor. OVN fixed it in
[26.03.3](https://www.ovn.org/en/releases/changelog_v26.03.3/) and 26.09.0.
The Agents page warns about the central version when it can read it.
Check the running process on the central host:

```sh
# Inside the existing Compose deployment:
docker compose exec ovn-central ovn-appctl -t ovn-northd version
# Or on a native OVN central host:
ovn-appctl -t ovn-northd version
```

This is a read-only query of the running daemon. An installed package version
alone is not sufficient if that daemon has not been restarted. On a logical
switch with stateful ACLs configured above tier 0, inspect the generated
southbound flows (run inside the central container for a Compose deployment;
set `LOGICAL_SWITCH` to the relevant logical switch name or UUID):

```sh
ovn-sbctl lflow-list "$LOGICAL_SWITCH" |
    grep -E 'ls_(in|out)_acl_eval' |
    grep 'priority=1 ' |
    grep 'ct_mark.blocked == 1'
```

For each direction using tiered ACLs, the fallback flow must also match
`reg8[30..31]` at the highest configured tier in that direction. On the affected
build that condition is missing. An untiered direction legitimately lacks the
condition, so don't interpret it as evidence of the bug. No matching rows,
unreadable output, or the presence of the condition alone does not establish
end-to-end revocation.

As of December 28, 2026, the Ubuntu 26.04 stable release, updates, security and
backports repositories offer only
[`ovn-central` 26.03.0-2](https://packages.ubuntu.com/resolute/ovn-central)
on amd64 and arm64. Do not enable `resolute-proposed` or change OVN release series to work around
this. Until a supported fixed build is in use and validated, do not rely on
security group rule removal alone for immediate isolation of established
connections. If isolation cannot wait, use an independent, authorized isolation
mechanism (such as stopping the affected workload) and verify the connection
can no longer pass traffic. Do not flush the site's conntrack state wholesale.

When a fixed package on the supported release series becomes available, check
`apt-cache policy ovn-central ovn-host` after refreshing package lists in an
isolated staging build. Refresh the Ubuntu base and rebuild the affected
images without reusing the package-install cache. Plan a maintenance window;
back up both OVN databases and verify a recovery path before changing
production. Follow the
[OVN upgrade order](https://docs.ovn.org/en/stable/intro/install/ovn-upgrades.html):
upgrade the chassis/host controllers first (`sudo strato-agent host setup` on each
host does that), then upgrade and restart the central service, preserving its persistent NB/SB database volumes. Verify the running
central version, the tier-gated logical flows, chassis connectivity and both
new and already-established connection revocation in a disposable staging
network before relying on the fix. A successful new-connection test alone is
not enough.
