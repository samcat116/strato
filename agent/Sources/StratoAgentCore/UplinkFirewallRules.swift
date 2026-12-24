import Foundation
import StratoShared

/// What this host's kernel may do with traffic from VMs at a routed site
/// (STR-444, ADR 0017).
///
/// Such traffic leaves through the host itself. Without these rules a VM could
/// connect to anything that listens on its own host or on another one.
public struct UplinkFirewallRules: Sendable, Equatable {
    public let bridge: String
    /// Its gateway address is the only one of the host's that answers VMs, and
    /// only to ping. Its pools hold every address that a VM's traffic can come
    /// from after OVN translated it.
    public let uplink: RoutedHostUplink
    /// The devices that lead to the outside network.
    public let links: [String]

    public init(bridge: String, uplink: RoutedHostUplink, links: [String]) {
        self.bridge = bridge
        self.uplink = uplink
        self.links = links
    }
}

public enum UplinkFirewallError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case unavailable(String)
    case commandFailed(String)
    /// The rules loaded, and were gone or different right after.
    case notKept

    public var description: String {
        switch self {
        case .unavailable(let reason): reason
        case .commandFailed(let output): "Could not set the firewall rules that keep VMs away from this host: \(output)"
        case .notKept: "Something removes the firewall rules that keep VMs away from this host as soon as they are set"
        }
    }
    public var errorDescription: String? { description }
}

extension UplinkFirewallRules {
    /// A table of its own, so that Docker's, firewalld's and an operator's rules
    /// stay as they are. A packet has to pass every table: these rules can only
    /// take away what the others allow, and nothing there can undo a drop here.
    public static let table = "strato_uplink"

    /// Input for `nft -f`, which applies all of it or nothing.
    ///
    /// The rules go by source address and not by interface, because a VM on
    /// another host arrives over an upstream link. Its own host has made sure by
    /// then that the source is a real one.
    public var script: String {
        """
        # Written by strato-agent, which overwrites changes made here.
        table inet \(Self.table)
        delete table inet \(Self.table)
        table inet \(Self.table) {
        \(set("pools4", type: "ipv4_addr", elements: uplink.pools.map { "\($0.networkAddress)/\($0.prefix)" }))
        \(set("pools6", type: "ipv6_addr", elements: uplink.pools6.map(\.description)))
        \(set("announced4", type: "ipv4_addr", elements: announced.filter { !$0.contains(":") }))
        \(set("announced6", type: "ipv6_addr", elements: announced.filter { $0.contains(":") }))
            chain from_bridge {
                # After connection tracking, which tells replies apart.
                type filter hook prerouting priority mangle; policy accept;
                iifname != "\(bridge)" accept
                icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept
                ip saddr @pools4 accept
                ip6 saddr @pools6 accept
                # VMs answer from their private address, and connect from the project's outside address.
                ip saddr @announced4 ct state { established, related } ct direction reply accept
                ip6 saddr @announced6 ct state { established, related } ct direction reply accept
                counter drop comment "source is not in the site's pools"
            }
            chain to_host {
                type filter hook input priority filter - 10; policy accept;
                iifname "lo" accept
                # A network's DNS resolver, whose guests choose their own addresses.
                iifname "\(resolverHostInterfacePrefix)*" accept
                ip saddr @pools4 jump vm_to_host
                ip6 saddr @pools6 jump vm_to_host
            }
            chain vm_to_host {
                ct state { established, related } ct direction reply accept
                iifname "\(bridge)" icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept
                ip daddr \(uplink.gateway.base) icmp type echo-request accept
        \(uplink.gateway6.map { "        ip6 daddr \($0.base) icmpv6 type echo-request accept\n" } ?? "")\
                counter drop comment "VM to host"
            }
            chain through_host {
                type filter hook forward priority filter - 10; policy accept;
                ip saddr @pools4 jump vm_through_host
                ip6 saddr @pools6 jump vm_through_host
            }
            chain vm_through_host {
                ct direction reply accept
                ct status dnat counter drop comment "VM to a published port"
                oifname { \(([bridge] + links).map { "\"\($0)\"" }.joined(separator: ", ")) } accept
                meta oifkind { "bridge", "veth" } counter drop comment "VM to a container"
            }
        }

        """
    }

    private var announced: [String] { uplink.announced.flatMap(\.routes).map(\.subnet) }

    private func set(_ name: String, type: String, elements: [String]) -> String {
        let elements =
            elements.isEmpty ? "" : "\n        elements = { \(Swift.Set(elements).sorted().joined(separator: ", ")) }"
        return """
                set \(name) {
                    type \(type)
                    flags interval
                    auto-merge\(elements)
                }
            """
    }
}
