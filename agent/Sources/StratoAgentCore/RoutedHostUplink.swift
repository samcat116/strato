import Foundation
import StratoShared

/// How outside traffic of this host's VMs leaves it at a routed site: the `path`
/// setting in `[host_uplink]` (STR-441). A path that stays inside Open vSwitch,
/// for smart NICs and DPUs, would be another case (ADR 0017).
public enum HostUplinkPath: String, Sendable, Equatable, CaseIterable {
    /// The provider bridge has no network card. The host's kernel routes between
    /// the bridge and the upstream links.
    case kernel
}

/// What the kernel path needs on a host of a routed site (STR-441).
///
/// Every host has the gateway's address on its own provider bridge. The bridges
/// aren't connected to each other, so that is not a conflict.
public struct RoutedHostUplink: Sendable, Equatable {
    public let gateway: IPv4CIDR
    public let gateway6: IPv6CIDR?
    /// The ranges that floating IPs and project routers have addresses from.
    public let pools: [IPv4CIDR]
    public let pools6: [IPv6CIDR]
    /// The cards from `[host_uplink] links`. Empty for the ones that the host's
    /// default routes use.
    public let links: [String]
    /// The address for tunnels to other hosts. Nil to leave the current one.
    public let tunnelAddress: String?
    /// Set at a peered site.
    public let shared: SharedUplinkAddress?
    /// The project networks that the site announces.
    public internal(set) var announced: [AnnouncedNetwork]

    public init(
        gateway: IPv4CIDR, gateway6: IPv6CIDR? = nil, pools: [IPv4CIDR] = [], pools6: [IPv6CIDR] = [],
        links: [String] = [], tunnelAddress: String? = nil, shared: SharedUplinkAddress? = nil,
        announced: [AnnouncedNetwork] = []
    ) {
        self.gateway = gateway
        self.gateway6 = gateway6
        self.pools = pools
        self.pools6 = pools6
        self.links = links
        self.tunnelAddress = tunnelAddress
        self.shared = shared
        self.announced = announced
    }

    public init(site: DesiredSiteUplink, host: HostUplinkConfig?, chassis: OVNChassisConfig) throws(SiteUplinkError) {
        guard let gateway = IPv4CIDR(site.gatewayCidr) else { throw .invalidGateway(site.gatewayCidr) }
        // The hosts of a peered site reach each other without a loopback address.
        let keepsTunnels =
            !chassis.bootstrapEnabled || chassis.encapIP?.isEmpty == false || site.uplinkType == .peered
        self.init(
            gateway: gateway, gateway6: site.optionalGatewayCidr6.flatMap(IPv6CIDR.init),
            pools: site.addressPools.values.compactMap(IPv4CIDR.init),
            pools6: site.addressPools.values.compactMap(IPv6CIDR.init),
            links: host?.links.map(\.interface) ?? [],
            tunnelAddress: keepsTunnels ? nil : host?.loopback?.description ?? host?.loopback6?.description,
            shared: SharedUplinkAddress(site: site), announced: AnnouncedNetwork.list(from: site))
    }

    /// The bridge's MAC address, the same on every host of the site: OVN stores
    /// one MAC address for the gateway, and all hosts use it. `02:04:` keeps it
    /// apart from the addresses that `OVNNaming` derives.
    public var macAddress: String {
        let raw = gateway.base.raw
        return String(
            format: "02:04:%02x:%02x:%02x:%02x", raw >> 24 & 0xff, raw >> 16 & 0xff, raw >> 8 & 0xff, raw & 0xff)
    }

    /// Frames that tell the project routers the gateway's MAC address, in hex. A
    /// site that was a LAN had another one, and routers keep it as long as they
    /// use it. The kernel's own announcement is an ARP request, which OVN ignores
    /// from outside a router's subnet, and at a routed site that is one address.
    public var announcements: [String] {
        func bytes(_ value: UInt64, _ count: Int) -> [UInt8] {
            (0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> (UInt64($0) * 8)) }
        }
        let ip = bytes(UInt64(gateway.base.raw), 4)
        let mac: [UInt8] = [0x02, 0x04] + ip
        let broadcast = [UInt8](repeating: 0xff, count: 6)
        // An ARP reply about the gateway, to everyone.
        var frames = [broadcast + mac + [0x08, 0x06, 0, 1, 8, 0, 6, 4, 0, 2] + mac + ip + broadcast + ip]
        if let base = gateway6?.base {
            let ip6 = bytes(base.hi, 8) + bytes(base.lo, 8)
            let allNodes: [UInt8] = [0xff, 0x02] + [UInt8](repeating: 0, count: 13) + [1]
            // A neighbor advertisement from a router that replaces what is known,
            // with the MAC address as its option.
            var message: [UInt8] = [136, 0, 0, 0, 0xa0, 0, 0, 0] + ip6 + [2, 1] + mac
            let sum = Self.checksum(ip6 + allNodes + bytes(UInt64(message.count), 4) + [0, 0, 0, 58] + message)
            message.replaceSubrange(2..<4, with: bytes(UInt64(sum), 2))
            frames.append(
                [0x33, 0x33, 0, 0, 0, 1] + mac + [0x86, 0xdd, 0x60, 0, 0, 0] + bytes(UInt64(message.count), 2)
                    + [58, 255] + ip6 + allNodes + message)
        }
        return frames.map { $0.map { String(format: "%02x", $0) }.joined() }
    }

    /// The Internet checksum (RFC 1071) of an even number of bytes.
    static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum = stride(from: 0, to: bytes.count, by: 2).reduce(UInt32(0)) {
            $0 + UInt32(bytes[$1]) << 8 + UInt32(bytes[$1 + 1])
        }
        while sum > 0xffff { sum = sum & 0xffff + sum >> 16 }
        return ~UInt16(sum)
    }

    /// The bridge's addresses.
    var addresses: [String] {
        ["\(gateway.base)/\(gateway.prefix)"] + (gateway6.map { ["\($0.base)/\($0.prefix)"] } ?? [])
    }

    /// A route into the bridge.
    struct Route: Equatable {
        let destination: String
        /// The project router that the range is behind. Nil for a range whose
        /// addresses are on the bridge's own network.
        var gateway: String?

        /// The arguments for `ip` after the destination.
        func arguments(bridge: String) -> [String] {
            guard let gateway else { return ["dev", bridge] }
            return ["via", gateway, "dev", bridge, "onlink", "metric", String(Self.fallbackMetric)]
        }

        /// A project's traffic has to enter OVN on its active gateway host, and
        /// OVN drops it anywhere else. That host announces the network to the
        /// others, so on those the BGP route has to win. FRR compares the first
        /// byte of a kernel route's metric with its own distance, which is 20.
        /// This makes it 254, the last before "never".
        static let fallbackMetric = 254 << 24
    }

    /// The ranges that the bridge's own subnets don't cover.
    var routes: [Route] {
        let v4 = pools.filter { !(gateway.contains($0.base) && gateway.prefix <= $0.prefix) }
        let v6 = pools6.filter { pool in
            gateway6.map { !($0.contains(pool.base) && $0.prefix <= pool.prefix) } ?? false
        }
        let behindRouters = announced.flatMap(\.routes).filter { !$0.isIPv6 || gateway6 != nil }
        return (v4.map { "\($0.networkAddress)/\($0.prefix)" } + v6.map(\.description)).map { Route(destination: $0) }
            + behindRouters.map { Route(destination: $0.subnet, gateway: $0.nextHop) }
    }

    /// The card that leads to the other hosts of a peered site: the one with an
    /// address in the same network as the shared address.
    func sharedCard(on host: HostRouting) -> String? {
        guard let shared else { return nil }
        return host.addresses.first { address in
            guard let cidr = IPv4CIDR(address.cidr) else { return false }
            return !SharedUplinkAddress.devices.contains(address.device) && cidr.base != shared.address
                && cidr.contains(shared.address)
        }?.device
    }

    /// Why this host can't route the site's ranges to its bridge: it would lose
    /// the network that the address or next hop is on.
    func conflict(with host: HostRouting, bridge: String?) -> String? {
        func range(of address: String) -> String? {
            if let address = IPv4Address(address) {
                return ([gateway] + pools).first { $0.contains(address) }.map { "\($0.networkAddress)/\($0.prefix)" }
            }
            guard let gateway6, let address = IPv6Address(address) else { return nil }
            return ([gateway6] + pools6).first { $0.contains(address) }?.description
        }
        for address in host.addresses where address.device != bridge {
            guard let range = range(of: address.ip) else { continue }
            return "This host has the address \(address.ip) on \(address.device), inside the site's range \(range). "
                + "A routed site needs ranges that are used for nothing else."
        }
        for route in host.defaultRoutes where route.device != bridge {
            guard let gateway = route.gateway, let range = range(of: gateway) else { continue }
            return "This host's default gateway \(gateway) is inside the site's range \(range). "
                + "A routed site needs ranges that are used for nothing else."
        }
        return nil
    }
}

/// The host's own addresses and routes, as far as a routed uplink has to know.
public struct HostRouting: Sendable, Equatable {
    public struct Address: Sendable, Equatable {
        public let device: String
        /// With the prefix, as `ip` prints it.
        public let cidr: String
        public var ip: String { String(cidr.prefix { $0 != "/" }) }

        public init(device: String, cidr: String) {
            self.device = device
            self.cidr = cidr
        }
    }

    /// A device that the agent may have made.
    public struct Link: Sendable, Equatable {
        public let mac: String
        /// The device that it is on top of.
        public let parent: String?
        public let isUp: Bool

        public init(mac: String, parent: String?, isUp: Bool = true) {
            self.mac = mac
            self.parent = parent
            self.isUp = isUp
        }
    }

    public struct Route: Sendable, Equatable {
        public let destination: String
        public let device: String?
        public let gateway: String?
        public let origin: String?
        /// A default route need not have a gateway, and an IPv4 route may use an IPv6 next hop.
        public let isIPv6: Bool
        /// Keep unreachable entries for conflict checks, but not as evidence of forwarding.
        public let canForward: Bool

        public init(
            destination: String, device: String?, gateway: String? = nil, origin: String? = nil, isIPv6: Bool? = nil,
            canForward: Bool = true
        ) {
            self.canForward = canForward
            self.isIPv6 = isIPv6 ?? destination.contains(":")
            self.destination = destination
            self.device = device
            self.gateway = gateway
            self.origin = origin
        }
    }

    /// Without link-local ones.
    public var addresses: [Address]
    /// The main table.
    public var routes: [Route]
    /// All network devices.
    public var devices: Set<String>
    /// Devices in this namespace that VMs send packets to: the DNS resolver's.
    public var guestDevices: Set<String>
    /// Devices whose IPv6 packets the host doesn't forward, by a routing rule.
    public var isolatedDevices: Set<String>
    /// By name.
    public var links: [String: Link]

    public init(
        addresses: [Address] = [], routes: [Route] = [], devices: Set<String> = [], guestDevices: Set<String> = [],
        isolatedDevices: Set<String> = [], links: [String: Link] = [:]
    ) {
        self.addresses = addresses
        self.routes = routes
        self.devices = devices
        self.guestDevices = guestDevices
        self.isolatedDevices = isolatedDevices
        self.links = links
    }

    /// Host addresses visible to peers. Exclude the uplink bridge unless a managed
    /// LAN translator needs its address for the site firewall. A routed host can
    /// have a public IPv4 address on `lo`, which translated traffic would reach.
    public func ownAddresses(bridge: String?, site: DesiredSiteUplink? = nil) -> [Address] {
        // A LAN bridge may also have a host address. Report it to managed NAT64
        // gateways, including on hosts that cannot themselves be gateways.
        let includeBridge = site?.uplinkType == .lan && site?.translation.managed == true
        return addresses.filter { address in
            if address.device == "lo" { return !address.cidr.contains(":") && !address.cidr.hasPrefix("127.") }
            return (includeBridge || address.device != bridge)
                && ![NAT64.bridge, NAT64.device].contains(address.device)
                && !SharedUplinkAddress.devices.contains(address.device)
                && !address.device.hasPrefix(resolverHostInterfacePrefix)
        }
    }

    var defaultRoutes: [Route] { routes.filter { $0.destination == "default" } }

    private struct LinkJSON: Decodable {
        struct Address: Decodable {
            let local: String?
            let prefixlen: Int?
            let scope: String?
        }
        let ifname: String?
        let address: String?
        let link: String?
        let flags: [String]?
        let addr_info: [Address]?
    }

    private struct RouteJSON: Decodable {
        struct Hop: Decodable {
            let gateway: String?
            let dev: String?
            let flags: [String]?
        }
        struct Via: Decodable {
            let host: String?
        }
        let dst: String
        let dev: String?
        let gateway: String?
        let via: Via?
        let `protocol`: String?
        let nexthops: [Hop]?
        let flags: [String]?
        let type: String?
    }

    private struct RuleJSON: Decodable {
        let iif: String?
        let action: String?
    }

    /// From `ip -j addr show`, `ip -j route show` for IPv4 then IPv6, and
    /// `ip -j -6 rule show`.
    public init(
        addressJSON: String, routeJSON: [String], ruleJSON: String, devices: Set<String>, guestDevices: Set<String>
    ) throws {
        // Some versions of iproute2 print nothing at all for an empty list.
        func decode<Row: Decodable>(_ type: Row.Type, _ json: String) throws -> [Row] {
            guard !json.allSatisfy(\.isWhitespace) else { return [] }
            return try JSONDecoder().decode([Row].self, from: Data(json.utf8))
        }
        let links = try decode(LinkJSON.self, addressJSON)
        let addresses = links.flatMap { link in
            (link.addr_info ?? []).compactMap { address -> Address? in
                guard let name = link.ifname, let local = address.local, let length = address.prefixlen,
                    address.scope != "link"
                else { return nil }
                return Address(device: name, cidr: "\(local)/\(length)")
            }
        }
        let routes = try routeJSON.enumerated().flatMap { index, json in
            try decode(RouteJSON.self, json).flatMap { route in
                let direct = RouteJSON.Hop(gateway: route.gateway ?? route.via?.host, dev: route.dev, flags: nil)
                return (route.nexthops ?? [direct]).map {
                    let flags = (route.flags ?? []) + ($0.flags ?? [])
                    return Route(
                        destination: route.dst, device: $0.dev, gateway: $0.gateway, origin: route.protocol,
                        isIPv6: index == 1,
                        canForward: (route.type ?? "unicast") == "unicast"
                            && !flags.contains("dead") && !flags.contains("linkdown"))
                }
            }
        }
        self.init(
            addresses: addresses, routes: routes, devices: devices, guestDevices: guestDevices,
            isolatedDevices: Set(
                try decode(RuleJSON.self, ruleJSON).filter { $0.action == "prohibit" }.compactMap(\.iif)),
            links: Dictionary(
                links.compactMap { link in
                    guard let name = link.ifname, let mac = link.address else { return nil }
                    return (name, .init(mac: mac, parent: link.link, isUp: link.flags?.contains("UP") ?? false))
                }, uniquingKeysWith: { first, _ in first }))
    }
}

/// One change to the host's own network settings.
public enum HostNetworkStep: Sendable, Equatable {
    /// Arguments for `ip`.
    case ip([String])
    /// A kernel setting, by its path under `/proc/sys`.
    case set(String, String)
}

extension HostNetworkStep {
    /// The number that marks the agent's own routes (`ip route ... proto`). No
    /// program has claimed it. 84 is OVN's.
    static let routeOrigin = "83"

    static func family(of cidr: String) -> [String] { cidr.contains(":") ? ["-6"] : [] }

    /// Stop the kernel from forwarding IPv6 packets that arrive on `device`.
    /// It has no setting for that: forwarding is on or off for the whole host,
    /// whatever the device's own `forwarding` says. Addresses of the host itself
    /// still work, because their rule comes first.
    static func isolateIPv6(_ device: String) -> [String] {
        ["-6", "rule", "add", "iif", device, "priority", "100", "prohibit"]
    }

    static func removeIPv6Isolation(_ device: String) -> [String] {
        ["-6", "rule", "del", "iif", device, "priority", "100", "prohibit"]
    }

    /// What the kernel path needs: the gateway's addresses on the bridge, a route
    /// to it for each other range, and forwarding between it and the links.
    ///
    /// `read` returns a kernel setting, or nil when the device doesn't exist yet.
    /// Only differences are returned. That matters for IPv6: writing the host-wide
    /// `forwarding` resets it on every device, even when the value stays the same.
    static func kernelPath(
        _ uplink: RoutedHostUplink, bridge: String, links: [String], isUp: Bool, host: HostRouting,
        read: (String) -> String?
    ) -> [HostNetworkStep] {
        let hasIPv6 = hasIPv6(read)
        var steps: [HostNetworkStep] = []
        func ensure(_ key: String, _ value: String) {
            if read(key) != value { steps.append(.set(key, value)) }
        }
        if !isUp { steps.append(.ip(["link", "set", "dev", bridge, "up"])) }

        // The bridge answers only for its own addresses, and asks with them.
        ensure("net/ipv4/conf/\(bridge)/arp_ignore", "1")
        ensure("net/ipv4/conf/\(bridge)/arp_announce", "2")
        // Traffic between two floating IPs on this host comes in and goes out
        // through the bridge, which must not tell the VMs to find a shorter way.
        // The kernel sends redirects if either of these is on.
        ensure("net/ipv4/conf/\(bridge)/send_redirects", "0")
        ensure("net/ipv4/conf/all/send_redirects", "0")
        if hasIPv6 { ensure("net/ipv6/conf/\(bridge)/accept_ra", "0") }

        for address in uplink.addresses
        where (hasIPv6 || !address.contains(":")) && !host.addresses.contains(.init(device: bridge, cidr: address)) {
            steps.append(
                .ip(
                    family(of: address) + ["addr", "replace", address, "dev", bridge]
                        // No other host is on this bridge to have the same address.
                        + (address.contains(":") ? ["nodad"] : [])))
        }
        for route in uplink.routes
        where (hasIPv6 || !route.destination.contains(":"))
            && !host.routes.contains(where: {
                $0.destination == route.destination && $0.gateway == route.gateway && $0.device == bridge
                    && $0.origin == routeOrigin
            })
        {
            steps.append(
                .ip(
                    family(of: route.destination) + ["route", "replace", route.destination]
                        + route.arguments(bridge: bridge) + ["proto", routeOrigin]))
        }

        for device in [bridge] + links {
            ensure(forwarding(device), "1")
            // Replies can come in on another link than the kernel would use, which
            // strict filtering drops. The stricter of the two settings counts.
            if read("net/ipv4/conf/all/rp_filter") == "1" || read(sourceFilter(device)) == "1" {
                ensure(sourceFilter(device), "2")
            }
        }
        // Spread connections over the links by their ports too, not only by their
        // addresses. Any other choice than the default is the operator's.
        if read("net/ipv4/fib_multipath_hash_policy") == "0" {
            steps.append(.set("net/ipv4/fib_multipath_hash_policy", "1"))
        }

        guard hasIPv6, uplink.gateway6 != nil else { return steps }
        if read("net/ipv6/fib_multipath_hash_policy") == "0" {
            steps.append(.set("net/ipv6/fib_multipath_hash_policy", "1"))
        }
        for device in host.guestDevices.subtracting(host.isolatedDevices).sorted() {
            steps.append(.ip(isolateIPv6(device)))
        }
        guard read("net/ipv6/conf/all/forwarding") != "1" else { return steps }
        // A host that forwards ignores router advertisements unless told
        // otherwise, and would lose a default route that it got from one.
        for device in host.devices.subtracting([bridge, "lo"]).sorted()
        where read("net/ipv6/conf/\(device)/accept_ra") == "1" {
            steps.append(.set("net/ipv6/conf/\(device)/accept_ra", "2"))
        }
        steps.append(.set("net/ipv6/conf/all/forwarding", "1"))
        return steps
    }

    /// False when the kernel was started without IPv6.
    static func hasIPv6(_ read: (String) -> String?) -> Bool { read("net/ipv6/conf/all/forwarding") != nil }

    /// Whether the kernel forwards IPv4 packets that arrive on `device`.
    static func forwarding(_ device: String) -> String { "net/ipv4/conf/\(device)/forwarding" }
    static func sourceFilter(_ device: String) -> String { "net/ipv4/conf/\(device)/rp_filter" }

    /// The settings to put back when a device is no longer part of an uplink.
    static let linkSettings: [@Sendable (String) -> String] = [{ forwarding($0) }, { sourceFilter($0) }]
    static let bridgeSettings: [@Sendable (String) -> String] =
        linkSettings + [
            { "net/ipv4/conf/\($0)/arp_ignore" }, { "net/ipv4/conf/\($0)/arp_announce" },
            { "net/ipv4/conf/\($0)/send_redirects" }, { "net/ipv6/conf/\($0)/accept_ra" },
        ]
}
