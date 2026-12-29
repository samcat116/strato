import Foundation
import StratoShared

/// What this host contributes to its site's uplink: the `[host_uplink]` section
/// (STR-433). It holds only what differs between hosts. What they share, such as
/// the gateway address, comes from the control plane as `DesiredSiteUplink`.
public struct HostUplinkConfig: Sendable, Equatable {
    /// The network card that connects the provider bridge to the outside at a
    /// LAN site. Routed sites leave it out.
    public let interface: String?
    /// The address other hosts reach this one at when it has no address on its
    /// links. Used at routed sites, and announced there.
    public let loopback: IPv4Address?
    public let loopback6: IPv6Address?
    /// The links to the site's upstream routers, at a BGP site. The kernel
    /// forwards between them and the bridge. Without any, it uses the devices of
    /// the host's default routes.
    public let links: [UplinkLink]
    /// The provider bridge. Nil for witness-only configuration without an
    /// explicit bridge: follow the existing OVS mapping as an unconfigured
    /// host would, rather than demanding a new bridge.
    public let bridge: String?
    /// The OVN name of the network behind the bridge. Must be the same on every
    /// host of a site, because the controller writes it into the shared database.
    public let physnet: String
    /// How outside traffic leaves the host at a routed site (STR-441).
    public let path: HostUplinkPath
    /// Optional independent router on the actual peering LAN. Required only
    /// when an operator enables the two-host peered takeover witness.
    public let peeredGatewayWitness: IPv4Address?

    public init(
        interface: String? = nil, loopback: IPv4Address? = nil, loopback6: IPv6Address? = nil,
        links: [UplinkLink] = [], bridge: String? = OVNUplinkConfig.defaultBridge,
        physnet: String = OVNUplinkConfig.defaultPhysnet, path: HostUplinkPath = .kernel,
        peeredGatewayWitness: IPv4Address? = nil
    ) {
        self.interface = interface
        self.loopback = loopback
        self.loopback6 = loopback6
        self.links = links
        self.bridge = bridge
        self.physnet = physnet
        self.path = path
        self.peeredGatewayWitness = peeredGatewayWitness
    }
}

/// One link to an upstream router. In the config file it is `"enp1s0f0"`, or
/// `"enp1s0f0=192.0.2.1"` to peer with a neighbor's address.
public struct UplinkLink: Sendable, Equatable {
    public let interface: String
    /// Nil to peer over the link itself, without addresses (BGP unnumbered).
    public let neighbor: UplinkNeighbor?

    public init(interface: String, neighbor: UplinkNeighbor? = nil) {
        self.interface = interface
        self.neighbor = neighbor
    }

    public init?(_ text: String) {
        let parts = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard NetworkInterfaceName.isValid(parts[0]) else { return nil }
        interface = parts[0]
        guard parts.count == 2 else {
            neighbor = nil
            return
        }
        guard let address = UplinkNeighbor(parts[1]) else { return nil }
        neighbor = address
    }
}

public enum UplinkNeighbor: Sendable, Equatable, CustomStringConvertible {
    case v4(IPv4Address)
    case v6(IPv6Address)

    public init?(_ text: String) {
        if let address = IPv4Address(text) {
            self = .v4(address)
        } else if let address = IPv6Address(text) {
            self = .v6(address)
        } else {
            return nil
        }
    }

    public var description: String {
        switch self {
        case .v4(let address): address.description
        case .v6(let address): address.description
        }
    }
}

/// Names the kernel accepts for a network device. Checked because these names
/// reach `ovs-vsctl` arguments and FRR's config file.
public enum NetworkInterfaceName {
    public static func isValid(_ name: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-@".utf8)
        return (1...15).contains(name.utf8.count) && name.utf8.allSatisfy(allowed.contains)
            && !name.hasPrefix("-") && !name.hasPrefix(".")
    }
}
