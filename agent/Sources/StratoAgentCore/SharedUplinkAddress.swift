import Foundation
import StratoShared

/// The address that the hosts of a peered site share (STR-447, ADR 0017).
///
/// FRR decides with VRRP which host answers for it. For that, each host has it
/// on network devices of its own, on top of the card that leads to the other
/// hosts. FRR turns them on only on the host that holds the address.
public struct SharedUplinkAddress: Sendable, Equatable {
    public static let device = "strato-vip4"
    public static let device6 = "strato-vip6"
    static let devices = [device, device6]

    public let address: IPv4Address
    public let address6: IPv6Address?

    public init(address: IPv4Address, address6: IPv6Address? = nil) {
        self.address = address
        self.address6 = address6
    }

    /// Nil at a site whose hosts share none.
    public init?(site: DesiredSiteUplink) {
        guard site.uplinkType == .peered, let address = site.optionalSharedAddress.flatMap(IPv4Address.init) else {
            return nil
        }
        self.init(address: address, address6: site.optionalSharedAddress6.flatMap(IPv6Address.init))
    }

    /// The VRRP group. It has to be unique on the network, where the router in
    /// front of the hosts or another site may use VRRP as well. The address is
    /// unique there, so its last part serves as the number.
    var routerID: Int {
        let last = Int(address.raw & 0xff)
        return last == 0 ? 255 : last
    }

    /// Whether `card` is on the network of the shared IPv6 address too. The hosts
    /// share both addresses on one card, and IPv6 can be on another one.
    func hasIPv6(_ card: String, on host: HostRouting) -> Bool {
        guard let address6 else { return true }
        return host.addresses.contains { $0.device == card && IPv6CIDR($0.cidr)?.contains(address6) == true }
    }

    /// The devices with the MAC addresses that VRRP prescribes, by which FRR
    /// finds them.
    var wanted: [(device: String, mac: String, cidr: String)] {
        [(Self.device, String(format: "00:00:5e:00:01:%02x", routerID), "\(address)/32")]
            + (address6.map { [(Self.device6, String(format: "00:00:5e:00:02:%02x", routerID), "\($0)/128")] } ?? [])
    }
}

/// One address family of a VRRP group, as FRR reports it.
public struct VRRPGroup: Sendable, Equatable {
    public let isIPv6: Bool
    /// `Master` on the host that has the address, `Backup` on one that waits to
    /// take it, and `Initialize` when VRRP isn't running.
    public let status: String

    public var isRunning: Bool { status != "Initialize" }

    public init(isIPv6: Bool, status: String) {
        self.isIPv6 = isIPv6
        self.status = status
    }

    /// Reads `show vrrp json`, without the families that have no address.
    static func parse(_ json: Data) throws -> [VRRPGroup] {
        struct Family: Decodable {
            let status: String
            let addresses: [String]?
        }
        struct Group: Decodable {
            let v4: Family?
            let v6: Family?
        }
        return try JSONDecoder().decode([Group].self, from: json).flatMap { group in
            [(false, group.v4), (true, group.v6)].compactMap { isIPv6, family in
                guard let family, family.addresses?.isEmpty == false else { return nil }
                return VRRPGroup(isIPv6: isIPv6, status: family.status)
            }
        }
    }
}

extension HostNetworkStep {
    /// Settings of the card that leads to the other hosts. The host has the
    /// shared address even while another host holds it, so this card must neither
    /// answer for it nor ask with it. The routers around would send the shared
    /// address's traffic to the wrong host.
    static let sharedCardSettings: [(key: @Sendable (String) -> String, value: String)] = [
        ({ "net/ipv4/conf/\($0)/arp_ignore" }, "1"),
        ({ "net/ipv4/conf/\($0)/arp_announce" }, "2"),
        // Traffic for a floating IP on another host leaves through the card that
        // it came in on. The router must keep sending it to the shared address.
        ({ "net/ipv4/conf/\($0)/send_redirects" }, "0"),
    ]

    /// Give the host the devices for the shared address, on top of `card`.
    static func sharedAddress(
        _ shared: SharedUplinkAddress, on card: String, host: HostRouting, read: (String) -> String?
    ) -> [HostNetworkStep] {
        var steps: [HostNetworkStep] = []
        func ensure(_ key: String, _ value: String) {
            if read(key) != value { steps.append(.set(key, value)) }
        }
        for (key, value) in sharedCardSettings { ensure(key(card), value) }
        let takesIPv6 = hasIPv6(read) && shared.hasIPv6(card, on: host)
        for (device, mac, cidr) in shared.wanted where device != SharedUplinkAddress.device6 || takesIPv6 {
            let current = host.links[device]
            let isUsable = current?.mac == mac && current?.parent == card
            if current != nil, !isUsable { steps.append(.ip(["link", "del", "dev", device])) }
            if !isUsable {
                steps.append(
                    .ip(["link", "add", device, "link", card, "address", mac, "type", "macvlan", "mode", "bridge"]))
            }
            let addresses = host.addresses.filter { $0.device == device }.map(\.cidr)
            let hasAddress = isUsable && addresses.contains(cidr)
            if !hasAddress {
                // Until FRR says that this host holds the address. Otherwise all
                // hosts would answer for it while FRR isn't running.
                steps.append(.ip(["link", "set", "dev", device, "protodown", "on"]))
            }
            func set(_ key: String, _ value: String) {
                if !isUsable || read(key) != value { steps.append(.set(key, value)) }
            }
            set("net/ipv4/conf/\(device)/arp_ignore", "1")
            set(forwarding(device), "1")
            // Packets come in here and their replies leave through the card.
            if [read("net/ipv4/conf/all/rp_filter"), read("net/ipv4/conf/default/rp_filter")].contains("1")
                || read(sourceFilter(device)) == "1"
            {
                set(sourceFilter(device), "2")
            }
            if cidr.contains(":") {
                // The device must not get addresses and routes from the LAN's
                // router, and the hosts have the same link-local address on it.
                for name in ["accept_ra", "autoconf", "accept_dad"] { set("net/ipv6/conf/\(device)/\(name)", "0") }
            }
            if isUsable {
                for address in addresses where address != cidr {
                    steps.append(.ip(family(of: address) + ["addr", "del", address, "dev", device]))
                }
            }
            if !hasAddress {
                steps.append(
                    .ip(
                        family(of: cidr) + ["addr", "add", cidr, "dev", device] + (cidr.contains(":") ? ["nodad"] : []))
                )
            }
            if !isUsable || current?.isUp != true { steps.append(.ip(["link", "set", "dev", device, "up"])) }
        }
        return steps
    }
}
