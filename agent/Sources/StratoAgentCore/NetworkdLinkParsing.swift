import Foundation
import StratoShared

extension NetworkdLink {
    private struct Status: Decodable {
        struct Entry: Decodable {
            let source: String?
            let `protocol`: Int?
            let scope: Int?
            let type: Int?
            let destination: [UInt8]?
            let destinationPrefixLength: Int?
            let address: [UInt8]?

            enum CodingKeys: String, CodingKey {
                case source = "ConfigSource"
                case `protocol` = "Protocol"
                case scope = "Scope"
                case type = "Type"
                case destination = "Destination"
                case destinationPrefixLength = "DestinationPrefixLength"
                case address = "Address"
            }
        }

        let type: String?
        let kind: String?
        let state: String?
        let networkFile: String?
        let dropIns: [String]?
        let dns: [Entry]?
        let addresses: [Entry]?
        let routes: [Entry]?

        enum CodingKeys: String, CodingKey {
            case type = "Type"
            case kind = "Kind"
            case state = "AdministrativeState"
            case networkFile = "NetworkFile"
            case dropIns = "NetworkFileDropins"
            case dns = "DNS"
            case addresses = "Addresses"
            case routes = "Routes"
        }
    }

    private struct Device: Decodable {
        struct Address: Decodable {
            let local: String?
            let prefixlen: Int?
            let scope: String?
            let temporary: Bool?
            let tentative: Bool?
            let dadfailed: Bool?
        }

        let address: String?
        let mtu: Int?
        let addresses: [Address]?

        enum CodingKeys: String, CodingKey {
            case address, mtu
            case addresses = "addr_info"
        }
    }

    private struct Route: Decodable {
        struct Hop: Decodable { let gateway: String? }
        let type: String?
        let dst: String
        let gateway: String?
        let table: String?
        let nexthops: [Hop]?
    }

    private static let unicast = 1
    private static let kernelProtocol = 2

    /// From `networkctl status` as JSON and as text, `ip -j addr show dev`, and
    /// `ip -j route show table all dev` for each address family.
    public init(name: String, statusJSON: String, statusText: String, addressJSON: String, routeJSON: [String]) throws {
        let decoder = JSONDecoder()
        let status = try decoder.decode(Status.self, from: Data(statusJSON.utf8))
        let device = try decoder.decode([Device].self, from: Data(addressJSON.utf8)).first
        let routes = try routeJSON.filter { !$0.allSatisfy(\.isWhitespace) }
            .flatMap { try decoder.decode([Route].self, from: Data($0.utf8)) }

        let addresses = (device?.addresses ?? []).filter {
            // The kernel replaces temporary addresses by itself, and the others count
            // once they are usable.
            $0.scope != "link" && $0.temporary != true && $0.tentative != true && $0.dadfailed != true
        }
        let ownAddresses = Set(addresses.compactMap(\.local))
        var foreign = (status.addresses ?? []).filter { $0.source == "foreign" }
            .compactMap { $0.address.flatMap(Self.text) }.filter(ownAddresses.contains).map { "the address \($0)" }
        foreign += (status.routes ?? []).filter {
            $0.source == "foreign" && $0.protocol != Self.kernelProtocol && $0.type == Self.unicast
        }.compactMap { route in
            route.destination.flatMap(Self.text).map { "the route to \($0)/\(route.destinationPrefixLength ?? 0)" }
        }

        self.init(
            name: name, hardwareAddress: device?.address ?? "", mtu: device?.mtu ?? 1500,
            isPhysicalCard: status.type == "ether" && status.kind == nil, state: status.state ?? "unmanaged",
            networkFile: status.networkFile, dropIns: status.dropIns ?? [],
            addressing: HostAddressing(
                addresses: Set(
                    addresses.compactMap { address in address.local.map { "\($0)/\(address.prefixlen ?? 0)" } }),
                routes: Set(
                    routes.filter {
                        ($0.type ?? "unicast") == "unicast" && $0.table != "local" && !$0.dst.hasPrefix("fe80:")
                            && !$0.dst.hasPrefix("ff00:")
                    }.flatMap { route in
                        (route.nexthops?.map(\.gateway) ?? [route.gateway]).map {
                            .init(destination: route.dst, gateway: $0, table: route.table ?? "main")
                        }
                    }),
                dnsServers: Set((status.dns ?? []).compactMap { $0.address.flatMap(Self.text) })),
            foreign: foreign, dhcpIdentity: Self.identity(after: "DHCPv4 Client ID: IAID:0x", in: statusText),
            dhcp6Identity: Self.identity(after: "DHCPv6 Client IAID: 0x", in: statusText))
    }

    private static func identity(after label: String, in text: String) -> UInt32? {
        guard let range = text.range(of: label) else { return nil }
        return UInt32(text[range.upperBound...].prefix { $0.isHexDigit }, radix: 16)
    }

    private static func text(_ bytes: [UInt8]) -> String? {
        var buffer = [CChar](repeating: 0, count: 64)
        let family: CInt = bytes.count == 4 ? AF_INET : AF_INET6
        guard bytes.count == 4 || bytes.count == 16,
            inet_ntop(family, bytes, &buffer, socklen_t(buffer.count)) != nil
        else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
