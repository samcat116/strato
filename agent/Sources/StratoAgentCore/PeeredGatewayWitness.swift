import StratoShared

/// Losing the other host's tunnels is ambiguous at a two-host peered site.
/// The two peers' BGP and VRRP cannot distinguish a failed peer from a cut-off
/// network controller. Look for an independent router on the peering LAN.
public struct PeeredGatewayWitness: Sendable, Equatable {
    public let interface: String
    public let addresses: Set<IPv4Address>

    public init?(site: DesiredSiteUplink, networkController: String, host: HostRouting) {
        guard let shared = SharedUplinkAddress(site: site),
            let own = site.hosts.values.first(where: { $0.optionalChassisName == networkController })?
                .optionalAddress.flatMap(IPv4Address.init)
        else { return nil }

        let cards = host.addresses.filter {
            guard let cidr = IPv4CIDR($0.cidr) else { return false }
            return cidr.base == own && cidr.contains(shared.address)
                && !SharedUplinkAddress.devices.contains($0.device)
        }
        guard let card = cards.first, Set(cards.map(\.device)).count == 1,
            let subnet = IPv4CIDR(card.cidr)
        else { return nil }

        // Only an independent, directly attached next hop on this very LAN
        // counts. A management VLAN, peer, or the site's own VIP is no witness.
        let excluded = Set(
            host.addresses.compactMap { IPv4Address($0.ip) }
                + site.hosts.values.compactMap { $0.optionalAddress.flatMap(IPv4Address.init) }
                + [shared.address])
        let routers = Set(
            host.defaultRoutes.compactMap { route -> IPv4Address? in
                guard route.device == card.device, route.origin != "bgp", route.origin != "186",
                    let router = route.gateway.flatMap(IPv4Address.init), subnet.contains(router),
                    !excluded.contains(router), router.raw != 0, router.raw >> 28 != 0xe,
                    subnet.prefix >= 31
                        || (router != subnet.networkAddress && router.raw != (subnet.base.raw | ~subnet.mask))
                else { return nil }
                return router
            })
        guard !routers.isEmpty else { return nil }
        interface = card.device
        addresses = routers
    }
}
