import StratoShared

/// What reaches this host from the interfaces of the networks' DNS resolvers.
///
/// They are in the host's own namespace (ADR 0008), so without these rules guests
/// could connect, at their resolver's address, to anything on the host that
/// listens on all addresses, such as SSH. The security group a project starts
/// with lets them.
public enum ResolverFirewallRules {
    static let table = HostFirewallTable.resolver.name

    /// Input for `nft -f`.
    public static let script = """
        # Written by strato-agent, which overwrites changes made here.
        table inet \(table)
        delete table inet \(table)
        table inet \(table) {
            chain to_host {
                type filter hook input priority filter - 10; policy accept;
                # An interface that an operator gave such a name isn't Open vSwitch's.
                iifname "\(resolverHostInterfacePrefix)*" meta iifkind "openvswitch" jump guest_to_host
            }
            chain guest_to_host {
                meta l4proto { tcp, udp } th dport \(NetworkResolverEndpoint.port) accept
                ct state { established, related } ct direction reply accept
                icmp type echo-request accept
                icmpv6 type { echo-request, nd-neighbor-solicit, nd-neighbor-advert } accept
                counter drop comment "guest to host"
            }
        }

        """
}
