import Foundation
import StratoShared

/// Operator-provided configuration for the site uplink OVN SNAT egress uses
/// (issue #342). SNAT needs a **dedicated** external IP on the provider
/// network — distinct from the host's own address, which the distributed OVN
/// router cannot claim without an ARP/address conflict — so this is explicit
/// config, never auto-detected from the host's default route. When absent, the
/// agent still realizes routers and cross-switch east-west, but no uplink or
/// SNAT (a network's `externalAccess` has no effect until it is configured).
public struct OVNUplinkConfig: Sendable, Equatable, Codable {
    /// The router gateway port's address on the provider network, `ip/prefix`
    /// (e.g. `203.0.113.2/24`). Must be an address the host does NOT own — it is
    /// also used as the SNAT `external_ip`. Only one router can hold it, so a
    /// site with several projects gives each router an address of its own and
    /// uses only the prefix from here (`addressed(for:)`).
    public let externalCIDR: String
    /// Next hop on the provider network for the router's default route. Without
    /// it the router has only its connected routes, so off-subnet egress fails.
    public let gateway: String?
    /// OVS provider bridge carrying the external network. Defaults to `br-ex`.
    public let bridge: String
    /// OVN physnet name mapped to `bridge`. Defaults to `physnet-strato`.
    public let physnet: String
    /// Optional IPv6 counterpart of `externalCIDR` — the router gateway port's
    /// address on the provider network, `ip/prefix` (e.g. `2001:db8::2/64`),
    /// also used as the IPv6 SNAT `external_ip`. Additive to the v4 uplink, not
    /// a replacement: `external_cidr` stays required (the gateway port's MAC is
    /// derived from it). Absent means dual-stack networks get v4 egress only.
    public let externalCIDR6: String?
    /// Next hop on the provider network for the router's IPv6 default route.
    /// Absent means no `::/0` route, so v6 egress is limited to the external
    /// subnet even when `externalCIDR6` is set.
    public let gateway6: String?

    public static let defaultBridge = "br-ex"
    public static let defaultPhysnet = "physnet-strato"

    enum CodingKeys: String, CodingKey {
        case externalCIDR = "external_cidr"
        case gateway
        case bridge
        case physnet
        case externalCIDR6 = "external_cidr6"
        case gateway6 = "gateway6"
    }

    public init(
        externalCIDR: String,
        gateway: String? = nil,
        bridge: String = OVNUplinkConfig.defaultBridge,
        physnet: String = OVNUplinkConfig.defaultPhysnet,
        externalCIDR6: String? = nil,
        gateway6: String? = nil
    ) {
        self.externalCIDR = externalCIDR
        self.gateway = gateway
        self.bridge = bridge
        self.physnet = physnet
        self.externalCIDR6 = externalCIDR6
        self.gateway6 = gateway6
    }

    /// The uplink as `router` should use it: with the router's own addresses in
    /// place of the configured ones when the control plane assigned any.
    ///
    /// Throws when an assigned IPv4 address cannot work on this uplink. Falling
    /// back to the configured address would give two routers the same one.
    ///
    /// IPv6 is optional, so a problem there must not take the IPv4 uplink with
    /// it. An assigned address that cannot work comes back as `unusableIPv6`, on
    /// an uplink without IPv6. An `externalCIDR6` that isn't valid is kept as it
    /// is, for `ensureUplink` to report and leave out.
    public func addressed(
        for router: DesiredRouter
    ) throws -> (uplink: OVNUplinkConfig, unusableIPv6: OVNUplinkAddressError?) {
        var externalCIDR = externalCIDR
        if let address = router.uplinkAddress {
            guard let subnet = IPv4CIDR(externalCIDR), let assigned = IPv4Address(address),
                subnet.contains(assigned), assigned.description != gateway
            else { throw OVNUplinkAddressError(address: address, subnet: externalCIDR, gateway: gateway) }
            externalCIDR = "\(assigned)/\(subnet.prefix)"
        }
        var externalCIDR6 = externalCIDR6
        var unusableIPv6: OVNUplinkAddressError?
        if let configured = externalCIDR6, let subnet = IPv6CIDR(configured), let address = router.uplinkAddress6 {
            if let assigned = IPv6Address(address), subnet.contains(assigned),
                assigned != gateway6.flatMap(IPv6Address.init)
            {
                externalCIDR6 = "\(assigned)/\(subnet.prefix)"
            } else {
                externalCIDR6 = nil
                unusableIPv6 = OVNUplinkAddressError(address: address, subnet: configured, gateway: gateway6)
            }
        }
        let uplink = OVNUplinkConfig(
            externalCIDR: externalCIDR, gateway: gateway, bridge: bridge, physnet: physnet,
            externalCIDR6: externalCIDR6, gateway6: gateway6)
        return (uplink, unusableIPv6)
    }

    /// The uplink that `router` gets on this host, or nil when there is none.
    ///
    /// The site's settings replace the subnet and next hop of `[ovn_uplink]`, for
    /// both address families: what one host has for itself must not differ from
    /// what the others use. Only a router without an address from the site's
    /// range still needs the one in `[ovn_uplink]`.
    public static func resolved(
        for router: DesiredRouter, site: DesiredSiteUplink?, configured: OVNUplinkConfig?, host: HostUplinkConfig?
    ) throws -> (uplink: OVNUplinkConfig, unusableIPv6: OVNUplinkAddressError?)? {
        guard let site else { return try configured?.addressed(for: router) }
        guard let gateway = IPv4CIDR(site.gatewayCidr) else {
            throw SiteUplinkError.invalidGateway(site.gatewayCidr)
        }
        switch site.uplinkType {
        case .lan: break
        case .bgp, .peered:
            return try routed(
                for: router, site: site, gateway: gateway.base,
                bridge: host?.bridge ?? configured?.bridge ?? defaultBridge,
                physnet: host?.physnet ?? configured?.physnet ?? defaultPhysnet)
        default: throw SiteUplinkError.unsupportedType(site.uplinkType)
        }
        guard let address = router.uplinkAddress ?? configured?.externalIP else { throw SiteUplinkError.noAddress }
        // An IPv6 problem must not take the IPv4 uplink with it, so a gateway
        // that is not valid leaves the router without IPv6 outside.
        let gateway6 = site.optionalGatewayCidr6.flatMap(IPv6CIDR.init)
        let address6 = gateway6 == nil ? nil : router.uplinkAddress6 ?? configured?.externalIP6
        var addressed = router
        addressed.uplinkAddress = address
        addressed.uplinkAddress6 = address6
        return try OVNUplinkConfig(
            externalCIDR: site.gatewayCidr, gateway: gateway.base.description,
            bridge: host?.bridge ?? configured?.bridge ?? defaultBridge,
            physnet: host?.physnet ?? configured?.physnet ?? defaultPhysnet,
            externalCIDR6: address6 == nil ? nil : gateway6?.description, gateway6: gateway6?.base.description
        ).addressed(for: addressed)
    }

    /// The uplink of `router` at a routed site (STR-441): its address alone, not
    /// in a subnet. The addresses of other projects are not on the same network
    /// there, and with a subnet OVN would look for them on it.
    private static func routed(
        for router: DesiredRouter, site: DesiredSiteUplink, gateway: IPv4Address, bridge: String, physnet: String
    ) throws -> (uplink: OVNUplinkConfig, unusableIPv6: OVNUplinkAddressError?) {
        guard let text = router.uplinkAddress else { throw SiteUplinkError.noAddressRange }
        guard let address = IPv4Address(text), address != gateway else {
            throw OVNUplinkAddressError(address: text, subnet: site.gatewayCidr, gateway: gateway.description)
        }
        let gateway6 = site.optionalGatewayCidr6.flatMap(IPv6CIDR.init)?.base
        var address6: IPv6Address?
        var unusableIPv6: OVNUplinkAddressError?
        if let gateway6, let text = router.uplinkAddress6 {
            address6 = IPv6Address(text)
            if address6 == nil || address6 == gateway6 {
                address6 = nil
                unusableIPv6 = OVNUplinkAddressError(
                    address: text, subnet: site.gatewayCidr6, gateway: gateway6.description)
            }
        }
        let uplink = OVNUplinkConfig(
            externalCIDR: "\(address)/32", gateway: gateway.description,
            bridge: bridge, physnet: physnet,
            externalCIDR6: address6.map { "\($0)/128" }, gateway6: address6 == nil ? nil : gateway6?.description)
        return (uplink, unusableIPv6)
    }

    /// Whether the next hop is outside the router's own subnet, as it always is
    /// at a routed site. OVN then has to be told which port leads to it.
    public static func isOffSubnet(_ nextHop: String, from cidr: String) -> Bool {
        if let subnet = IPv4CIDR(cidr), let hop = IPv4Address(nextHop) { return !subnet.contains(hop) }
        if let subnet = IPv6CIDR(cidr), let hop = IPv6Address(nextHop) {
            return !subnet.contains(hop) && !hop.isLinkLocal
        }
        return false
    }

    /// The dedicated external IP (host portion of `externalCIDR`), used as the
    /// SNAT `external_ip` and to derive the gateway router port's MAC. Nil when
    /// `externalCIDR` isn't a valid `ip/prefix`.
    public var externalIP: String? {
        let parts = externalCIDR.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let ip = parts.first, IPv4Address(String(ip)) != nil else { return nil }
        return String(ip)
    }

    /// The dedicated external IPv6 address (host portion of `externalCIDR6`),
    /// used as the IPv6 SNAT `external_ip`. Canonicalized to RFC 5952 form so
    /// it compares equal to what OVN reports back and SNAT rules don't churn.
    /// Nil when `externalCIDR6` is absent or isn't a valid `ip/prefix` —
    /// including an out-of-range prefix like `/129`. Parsed through `IPv6CIDR`,
    /// the *same* validation `ensureUplink` uses to decide whether the gateway
    /// router port gets a v6 address: were this laxer, a bad prefix would leave
    /// the port v4-only while SNAT still translated to an address the port
    /// never claimed.
    public var externalIP6: String? {
        guard let externalCIDR6, let cidr6 = IPv6CIDR(externalCIDR6) else { return nil }
        return cidr6.base.description
    }
}

/// An address from the site's uplink range that this host's uplink cannot use.
public struct OVNUplinkAddressError: Error, Equatable, CustomStringConvertible, LocalizedError {
    public let address: String
    public let subnet: String
    public let gateway: String?

    public var description: String {
        address == gateway
            ? "The site's uplink range includes \(address), which is this host's uplink gateway"
            : "The site's uplink address \(address) is outside this host's uplink subnet \(subnet)"
    }
    public var errorDescription: String? { description }
}

/// Why the site's uplink settings give a router no uplink.
public enum SiteUplinkError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case unsupportedType(SiteUplinkType)
    case invalidGateway(String)
    case noAddress
    case noAddressRange

    public var description: String {
        switch self {
        case .unsupportedType:
            "This agent version can't set up the type of uplink that the site has"
        case .invalidGateway(let gateway):
            "The site's uplink gateway '\(gateway)' is not an IPv4 address with a prefix"
        case .noAddress:
            "The site has no range of uplink addresses, and this host has no [ovn_uplink] external_cidr, "
                + "so the project's router has no address for outside traffic"
        case .noAddressRange:
            "A routed site needs a range of uplink addresses, and this one has none, so the project's router has no "
                + "address for outside traffic"
        }
    }
    public var errorDescription: String? { description }
}
