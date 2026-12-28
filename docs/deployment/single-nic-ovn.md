# Hosts with one network card

This page shows how to put a host's only network card on the uplink bridge
without losing the host's own connection.

At a LAN site, a host's card has to be a port of the uplink bridge before floating
IPs work on that host. A card in a bridge can't carry the host's own addresses, so
on a host with one card, those addresses have to move to the bridge too. One command
does that:

```bash
sudo strato-agent host-uplink move
```

The host and its VMs then share the card. Only an operator starts this. The agent
never moves a card that the host uses.

Hosts with a second card, or with a VLAN interface that the host doesn't use itself,
don't need it. Set [`[host_uplink] interface`](https://github.com/samcat116/strato/blob/main/agent/config.toml.example)
there instead.

## What you need

- systemd-networkd, set up by hand or through Netplan. The command refuses hosts
  that use NetworkManager, ifupdown or another network manager.
- A plain network card. Bonds, VLANs and Linux bridges on the card are refused.
- Open vSwitch, running and enabled at boot. The [agent installer](./agents.md#one-command-install)
  takes care of that.
- A free address on the LAN for each project's router. Set it in the site's uplink
  settings. It must not be the host's own address.

IPv4, IPv6, DHCP, router advertisements and fixed addresses all work, also together.

## Before you move

The host is off the network for a few seconds, and so are VMs that already use the
bridge. Pick a quiet moment. If you can, have a console ready: the command undoes a
failed move by itself, but it can't help with a switch port that blocks the host.
Port security can do that once VMs send from other MAC addresses.

Look at the plan first. This changes nothing:

```bash
sudo strato-agent host-uplink move --dry-run
```

It lists the addresses, routes and DNS servers that move, and prints every file that
the command would write. If something stands in the way, it says what. It also warns
about firewall and policy routing rules that name the card. The host's traffic uses
the bridge after the move, so add the bridge to such rules first.

## Move the card

Run the command in an SSH session:

```bash
sudo strato-agent host-uplink move
```

1. It saves the move in `/etc/strato/host-uplink-move.json` and prepares the undo.
2. The card joins the bridge. The bridge gets the card's MAC address, its networkd
   configuration and its DHCP identity, so the host keeps its addresses.
3. It checks that every address, route and DNS server is back, and that the gateway
   and the control plane answer. They have 60 seconds (`--check-timeout`).
4. It asks you to type `yes`. That proves that you can still reach the host. You have
   120 seconds (`--confirm-timeout`).

The SSH session normally survives. If it doesn't, connect again and run:

```bash
sudo strato-agent host-uplink confirm
```

For scripts, `--yes` skips the first question and `--no-confirm` the last one. With
`--no-confirm`, nothing proves that anyone can reach the host from outside.
`--skip-control-plane-check` leaves the control plane out of step 3.

## When a move is undone

The host goes back to its old setup by itself when:

- a check fails, or nobody confirms in time
- the process that runs the move dies or hangs
- the host restarts before you confirm

This needs neither the agent nor the control plane. `host-uplink status` shows what
happened, and `journalctl -u strato-uplink-move -u strato-uplink-recovery` has the
details.

If networkd can't bring the old setup back, for example because the DHCP server is
gone too, the command adds the old addresses, routes and DNS servers by hand. The
status is then `undoFailed`. The addresses work, but are not renewed. Run
`host-uplink undo` once the cause is fixed. A restart tries again too.

## Move it back

```bash
sudo strato-agent host-uplink undo
```

VMs on the host lose their outside connection. The bridge stays if the agent, OVN or
another port uses it.

## Change the host's network later

The command doesn't change your Netplan or networkd files. It adds its own files,
which take priority:

| File | Purpose |
| --- | --- |
| `/etc/systemd/network/05-strato-uplink-<bridge>.network` | The card's configuration, for the bridge |
| `/etc/systemd/network/05-strato-uplink-<card>.network` | Keeps addresses off the card |
| `/etc/systemd/system/systemd-networkd-wait-online.service.d/90-strato-uplink.conf` | Waits for the bridge at boot. Only on hosts that waited for the card |

So a later change to the card's configuration has no effect on the bridge.
`host-uplink status` tells you when the two differ. To apply a change, run
`host-uplink undo`, change the configuration, and run `host-uplink move` again.

`netplan apply` keeps the host online, but may print that it can't find an interface
that matches the card, because the bridge has the same MAC address.

## Limits

::: danger
Never run `ovs-vsctl add-port br-ex <card>` on a host that you reach through that
card. That takes the addresses away and undoes nothing.
:::

::: info Tested platforms
Tested on Ubuntu 26.04 in virtual machines, with Netplan. Not yet tested on
physical hosts.
:::
