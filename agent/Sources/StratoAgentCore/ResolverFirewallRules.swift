import StratoShared

/// What reaches this host from the interfaces of the networks' DNS resolvers.
///
/// They are in the host's own namespace (ADR 0008), so without these rules guests
/// could connect, at their resolver's address, to anything on the host that
/// listens on all addresses, such as SSH. The security group a project starts
/// with lets them.
public struct ResolverFirewallRules: Sendable, Equatable {
    static let table = HostFirewallTable.resolver.name

    /// A resolver interface whose guests reach the S3 gateway there (ADR 0024).
    public struct ObjectStorage: Sendable, Equatable {
        public let interface: String
        /// The network's IPv4 resolver address.
        public let address: String
        /// The gateway's port, which guests connect to.
        public let port: Int

        public init(interface: String, address: String, port: Int) {
            self.interface = interface
            self.address = address
            self.port = port
        }
    }

    public let objectStorage: [ObjectStorage]

    public init(objectStorage: [ObjectStorage] = []) {
        self.objectStorage = objectStorage.sorted { $0.interface < $1.interface }
    }

    /// Input for `nft -f`.
    public var script: String {
        """
        # Written by strato-agent, which overwrites changes made here.
        table inet \(Self.table)
        delete table inet \(Self.table)
        table inet \(Self.table) {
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
        \(objectStorage.isEmpty ? "" : "        ct status dnat tcp dport \(ObjectGatewayProxy.port) accept\n")\
                counter drop comment "guest to host"
            }
        \(proxyChain)\
        }

        """
    }

    /// Leads the gateway's port to the proxy, which can't listen there itself: a
    /// service that has the port on all of the host's addresses keeps it from
    /// being taken on this one.
    private var proxyChain: String {
        guard !objectStorage.isEmpty else { return "" }
        let rules = objectStorage.map {
            "        iifname \"\($0.interface)\" ip daddr \($0.address) tcp dport \($0.port) "
                + "dnat ip to \($0.address):\(ObjectGatewayProxy.port)\n"
        }
        return """
                chain to_proxy {
                    type nat hook prerouting priority dstnat; policy accept;
            \(rules.joined())\
                }

            """
    }
}
