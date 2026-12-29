# Resolving Names from Outside

Strato can answer DNS queries from clients on your own network, so that a laptop
or a server outside Strato can open `web.acme.internal`. This page covers the
client side: what to turn on, and how to point your DNS servers and clients at
Strato. [DNS](../architecture/dns.md#resolving-a-zone-from-outside) describes how
it works.

## Before you start

1. **Run the DNS server.** It is off by default. Turn it on for
   [Docker Compose](./docker-compose.md#resolving-names-from-outside) or
   [Kubernetes](./kubernetes.md#resolving-names-from-outside), and allow
   the addresses that will ask it. If your clients go through a DNS server of
   your own, that server is the one to allow.
2. **Turn on the zone.** A system administrator does this on the zone's page
   under **Resolve from Outside**, or with
   `strato dns zone inbound enable <zone-id>`.
3. **Route to the VMs.** The answers are private addresses. The network needs
   external access, your router needs a route to its subnet, and its security
   groups must allow the traffic. The zone's page names networks without external
   access.

   At a site of type BGP, Strato can give your router that route. Someone with the
   `network:announce` permission on the network and its site, such as a system administrator, turns it on for
   each network: with **Announce** on the Networks page, or with
   `strato network announcement enable <network-id>`. Nothing has to be added to
   your router, as long as it accepts private ranges from the site's hosts. A
   subnet that another project at the site already announces is refused. At any
   other site, add a static route.

   Both ways are described in
   [Reaching private subnets from outside](../architecture/networking.md#reaching-private-subnets-from-outside).

Then ask the server directly, before changing anything else:

```bash
dig @192.0.2.10 web.acme.internal
```

`REFUSED` means that the client is not on the allowlist, or that the zone is not
on.

The examples below use `192.0.2.10` for Strato's DNS server and `acme.internal`
for the zone.

## Forward from your own DNS server

This is the usual setup. Clients keep their DNS server, and it forwards Strato's
zones.

::: warning DNSSEC
A DNS server that validates DNSSEC rejects a private name such as `.internal`,
because the public DNS has signed proof that it does not exist. Clients then get
`SERVFAIL`. The examples exempt the zone from validation. A zone below a public
domain that is signed needs the same exemption.
:::

### BIND

```text
options {
    validate-except { "acme.internal"; };
};

zone "acme.internal" {
    type forward;
    forward only;
    forwarders { 192.0.2.10; };
};
```

If you already have an `options` block, add the line to it. To keep a copy of the
zone instead, so that names resolve while Strato's DNS server is down, let this
server transfer zones in Strato's DNS settings and use a secondary zone. A
secondary needs no DNSSEC exemption.

```text
zone "acme.internal" {
    type secondary;
    primaries { 192.0.2.10; };
    file "acme.internal.db";
};
```

### Unbound

```text
server:
    domain-insecure: "acme.internal"
    private-domain: "acme.internal"

forward-zone:
    name: "acme.internal"
    forward-addr: 192.0.2.10
```

`private-domain` matters when `private-address` is set, which is how firewalls such
as pfSense and OPNsense protect against DNS rebinding. Without it Unbound removes
the private addresses and clients get an empty answer.

### Windows Server DNS

```powershell
Add-DnsServerConditionalForwarderZone -Name "acme.internal" -MasterServers 192.0.2.10
```

Add `-ReplicationScope Forest` to share it with the other domain controllers.
Windows validates DNSSEC only when the server has a trust anchor. Check with
`Get-DnsServerTrustAnchor -Name .` if clients get a server failure.

### Tailscale

In the admin console, open **DNS**, add a custom nameserver with the address of
Strato's DNS server, and restrict it to `acme.internal`. Devices need a way to
reach both that address and the VMs, so advertise the DNS server's address and the
VMs' subnets from a [subnet router](https://tailscale.com/docs/features/subnet-routers).
Subnet routers translate addresses by default, so allow the subnet router's
address in Strato's DNS settings.

## Configure one Mac

macOS can send one domain to another DNS server without changing the rest:

```bash
sudo mkdir -p /etc/resolver
echo "nameserver 192.0.2.10" | sudo tee /etc/resolver/acme.internal
```

`dig` and `nslookup` ignore this file. Check it with
`dscacheutil -q host -a name web.acme.internal`.

## Look up names from addresses

Strato also serves reverse zones for the addresses in the zones that are on: one
for each IPv4 `/24` and each IPv6 `/64`. Forward them the same way. For
`10.20.0.0/24` the zone is `0.20.10.in-addr.arpa`.

Projects share these reverse zones when their addresses fall in the same range. A
reverse zone that someone made by hand is not checked against them either: if you
turn on `7.0.20.10.in-addr.arpa`, it decides the name of `10.20.0.7`, whichever
project that VM is in. Turn on hand-made reverse zones only for projects you trust
with those addresses.

- BIND needs the reverse zone in `validate-except` too.
- Unbound answers for private reverse zones itself until told not to:

```text
server:
    local-zone: "10.in-addr.arpa" nodefault
    domain-insecure: "0.20.10.in-addr.arpa"

forward-zone:
    name: "0.20.10.in-addr.arpa"
    forward-addr: 192.0.2.10
```

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `REFUSED` | The asking address is not on the allowlist, or the zone is off. With a DNS server of your own in between, its address is the one that counts. |
| `SERVFAIL` through your DNS server, but Strato's answers directly | DNSSEC validation. Add the exemption above. |
| An empty answer through your DNS server | It removes private addresses from answers. Look for "DNS rebinding protection". |
| The name resolves but the connection times out | No route to the VM's subnet, no external access on its network, or a security group. |
| A new name is missing for up to 30 seconds | A resolver asked for it before it existed and remembers the answer that long. |
| Old answers stay after a change | Records keep their TTL, 300 seconds unless you set another. |
