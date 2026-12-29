import StratoShared

/// Losing the other host's tunnels is ambiguous at a two-host peered site.
/// An operator can explicitly choose an independent router on the peering
/// LAN. Never guess this router from default routes: a site can have no
/// default on this link, or lose its default at precisely the wrong moment.
public struct PeeredGatewayWitness: Sendable, Equatable {
    public let interface: String
    public let address: IPv4Address
    public let sourceAddress: IPv4Address

    public static func isUnicastRouterAddress(_ address: IPv4Address) -> Bool {
        let first = address.raw >> 24
        return first != 0 && first != 127 && first < 224
    }

    public init?(
        site: DesiredSiteUplink, networkController: String, host: HostRouting, configuredAddress: IPv4Address
    ) {
        guard let shared = SharedUplinkAddress(site: site),
            let own = site.hosts.values.first(where: { $0.optionalChassisName == networkController })?
                .optionalAddress.flatMap(IPv4Address.init)
        else { return nil }

        // Match the routed uplink's shared-card selection, rejecting ambiguous
        // overlapping subnets rather than probing a management/other interface.
        let cards = host.addresses.filter {
            guard let cidr = IPv4CIDR($0.cidr) else { return false }
            return cidr.base != shared.address && cidr.contains(shared.address)
                && !SharedUplinkAddress.devices.contains($0.device)
        }
        guard Set(cards.map(\.device)).count == 1,
            let card = cards.first(where: { IPv4CIDR($0.cidr)?.base == own }),
            let subnet = IPv4CIDR(card.cidr)
        else { return nil }

        // The operator must choose a router independent of the two peers,
        // and it must actually be directly attached on the peering subnet.
        let excluded = Set(
            host.addresses.compactMap { IPv4Address($0.ip) }
                + site.hosts.values.compactMap { $0.optionalAddress.flatMap(IPv4Address.init) }
                + [shared.address])
        guard Self.isUnicastRouterAddress(configuredAddress), subnet.contains(configuredAddress),
            !excluded.contains(configuredAddress),
            subnet.prefix >= 31
                || (configuredAddress != subnet.networkAddress
                    && configuredAddress.raw != (subnet.base.raw | ~subnet.mask))
        else { return nil }

        interface = card.device
        address = configuredAddress
        sourceAddress = own
    }
}
