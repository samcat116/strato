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
