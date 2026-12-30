import Foundation
import SwiftProtobuf

// Shared IP address values used by the control plane (IPAM, validation), the
// agent (OVN programming, guest provisioning), and the wire DTOs. Foundation
// has no portable address types, so these are ours. IPv6 strings MUST be
// canonicalized (RFC 5952) at every write boundary: the database enforces
// address uniqueness by string comparison, so "fd00::1" and "FD00:0:0::1"
// must never both reach storage.

/// A number as written in an address or prefix: decimal digits only. `Int("+1")`
/// is 1, and some parsers read `010` as octal, so signs and leading zeros would
/// give text that other software refuses or understands differently.
private func strictDecimal(_ text: some StringProtocol, upTo limit: Int) -> Int? {
    guard (1...3).contains(text.utf8.count), text.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
        text.utf8.count == 1 || text.utf8.first != 0x30,
        let value = Int(text), value <= limit
    else { return nil }
    return value
}

/// Address family discriminator, stored alongside addresses in the database
/// and used to split mixed lists (e.g. DNS servers) when programming
/// family-specific config.
public typealias IPFamily = Strato_Agent_V1_IPFamily
extension Strato_Agent_V1_IPFamily: Codable {

    /// Returns whether `address` is valid for this family.
    public func matches(_ address: String) -> Bool {
        switch self {
        case .ipv4:
            IPv4Address(address) != nil
        case .ipv6:
            IPv6Address(address) != nil
        case .unspecified, .UNRECOGNIZED:
            false
        }
    }

    public var protocolValue: String {
        switch self {
        case .ipv4: return "ipv4"
        case .ipv6: return "ipv6"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "ipv4": self = .ipv4
        case "ipv6": self = .ipv6
        default: return nil
        }
    }

    public init(from decoder: any Swift.Decoder) throws {
        self = try LegacyJSONEnum.decode(from: decoder, using: Self.init(rawValue:))
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try LegacyJSONEnum.encode(self, as: protocolValue, to: encoder)
    }
}

// MARK: - MAC

/// A canonical unicast Ethernet MAC address.
///
/// Parsing accepts hexadecimal octets in either case, but requires the wire
/// shape Strato stores and sends: six two-digit octets separated by colons.
/// `description` is always lowercase. The all-zero address and every group
/// address (the I/G bit, including broadcast) are rejected because neither may
/// identify a workload port.
///
/// Globally administered unicast addresses remain parseable for legacy rows
/// and externally supplied hardware identities. New Strato allocations must
/// use `init(allocated:)`, which additionally requires the U/L bit.
public struct MACAddress: CustomStringConvertible, Equatable, Hashable, Sendable {
    /// The low 48 bits contain the address in network byte order.
    public let raw: UInt64

    public init?(_ string: String) {
        let parts = string.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6 else { return nil }

        var raw: UInt64 = 0
        for part in parts {
            let isHexOctet =
                part.utf8.count == 2
                && part.utf8.allSatisfy { byte in
                    switch byte {
                    case 0x30...0x39, 0x41...0x46, 0x61...0x66:
                        return true
                    default:
                        return false
                    }
                }
            guard isHexOctet, let octet = UInt8(part, radix: 16) else { return nil }
            raw = (raw << 8) | UInt64(octet)
        }

        guard raw != 0, raw & 0x01_00_00_00_00_00 == 0 else { return nil }
        self.raw = raw
    }

    /// Parses an address intended for allocation to a Strato-managed port.
    /// Allocated addresses must be locally administered as well as unicast.
    public init?(allocated string: String) {
        guard let address = MACAddress(string), address.isLocallyAdministered else { return nil }
        self = address
    }

    /// Whether the U/L bit in the first octet is set.
    public var isLocallyAdministered: Bool {
        raw & 0x02_00_00_00_00_00 != 0
    }

    public var description: String {
        stride(from: 40, through: 0, by: -8)
            .map { String(format: "%02x", Int((raw >> UInt64($0)) & 0xff)) }
            .joined(separator: ":")
    }
}

// MARK: - IPv4

/// Minimal IPv4 address value for subnet math.
public struct IPv4Address: CustomStringConvertible, Equatable, Hashable, Sendable {
    public let raw: UInt32

    public init(raw: UInt32) {
        self.raw = raw
    }

    public init?(_ string: String) {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard let octet = strictDecimal(part, upTo: 255) else { return nil }
            value = (value << 8) | UInt32(octet)
        }
        self.raw = value
    }

    /// The prefix length when this address is a contiguous netmask
    /// (e.g. 255.255.255.0 → 24); nil for non-contiguous masks.
    public var prefixLength: Int? {
        let ones = raw.nonzeroBitCount
        // A valid mask is `ones` set bits followed only by zeros.
        guard raw == (ones == 0 ? 0 : ~UInt32(0) << (32 - ones)) else { return nil }
        return ones
    }

    public var description: String {
        "\((raw >> 24) & 0xff).\((raw >> 16) & 0xff).\((raw >> 8) & 0xff).\(raw & 0xff)"
    }
}

/// An IPv4 network in CIDR notation. `base` is the address as written (not
/// masked); use `networkAddress` for the masked form. `description` is the
/// masked form with the prefix, which is what storage and OVN need: OVN refuses
/// a masked address with host bits set.
public struct IPv4CIDR: CustomStringConvertible, Equatable, Sendable {
    public let base: IPv4Address
    public let prefix: Int

    public init(base: IPv4Address, prefix: Int) {
        self.base = base
        self.prefix = prefix
    }

    public init?(_ string: String) {
        let parts = string.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
            let base = IPv4Address(String(parts[0])),
            let prefix = strictDecimal(parts[1], upTo: 32)
        else {
            return nil
        }
        self.base = base
        self.prefix = prefix
    }

    public var mask: UInt32 {
        prefix == 0 ? 0 : ~UInt32(0) << (32 - prefix)
    }

    /// The subnet mask in the dotted-quad form used by guest network config.
    public var netmask: IPv4Address {
        IPv4Address(raw: mask)
    }

    public var networkAddress: IPv4Address {
        IPv4Address(raw: base.raw & mask)
    }

    public var description: String {
        "\(networkAddress)/\(prefix)"
    }

    public func contains(_ address: IPv4Address) -> Bool {
        (address.raw & mask) == (base.raw & mask)
    }

    public func overlaps(_ other: IPv4CIDR) -> Bool {
        let narrow = Swift.min(prefix, other.prefix)
        let sharedMask: UInt32 = narrow == 0 ? 0 : ~UInt32(0) << (32 - narrow)
        return (base.raw & sharedMask) == (other.base.raw & sharedMask)
    }

    /// The first host address (conventionally the gateway).
    public var firstHost: IPv4Address {
        IPv4Address(raw: networkAddress.raw + 1)
    }
}

// MARK: - IPv6

/// IPv6 address value backed by two 64-bit halves (network-order: `hi` holds
/// the first 8 bytes). Parses full and `::`-compressed textual forms
/// (including embedded dotted-quad tails like `::ffff:192.0.2.1`); rejects
/// zone IDs. `description` is the RFC 5952 canonical form — lowercase hex,
/// no leading zeros, longest zero run compressed.
public struct IPv6Address: CustomStringConvertible, Equatable, Hashable, Sendable {
    public let hi: UInt64
    public let lo: UInt64

    public init(hi: UInt64, lo: UInt64) {
        self.hi = hi
        self.lo = lo
    }

    public init?(_ string: String) {
        // Zone IDs (fe80::1%eth0) are host-scoped and never valid in our data.
        guard !string.contains("%") else { return nil }

        let halves = string.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }

        func groups(of part: String) -> [UInt16]? {
            guard !part.isEmpty else { return [] }
            var result: [UInt16] = []
            let pieces = part.split(separator: ":", omittingEmptySubsequences: false)
            for (index, piece) in pieces.enumerated() {
                if piece.contains(".") {
                    // Embedded IPv4 tail — only valid as the final piece.
                    guard index == pieces.count - 1, let v4 = IPv4Address(String(piece)) else { return nil }
                    result.append(UInt16(v4.raw >> 16))
                    result.append(UInt16(v4.raw & 0xffff))
                } else {
                    guard (1...4).contains(piece.utf8.count), piece.first?.isHexDigit == true,
                        let value = UInt16(piece, radix: 16)
                    else { return nil }
                    result.append(value)
                }
            }
            return result
        }

        var words: [UInt16]
        if halves.count == 2 {
            guard let head = groups(of: halves[0]), let tail = groups(of: halves[1]),
                head.count + tail.count <= 7
            else { return nil }
            words = head + Array(repeating: 0, count: 8 - head.count - tail.count) + tail
        } else {
            guard let all = groups(of: halves[0]), all.count == 8 else { return nil }
            words = all
        }

        var hi: UInt64 = 0
        var lo: UInt64 = 0
        for word in words[0..<4] { hi = (hi << 16) | UInt64(word) }
        for word in words[4..<8] { lo = (lo << 16) | UInt64(word) }
        self.hi = hi
        self.lo = lo
    }

    /// RFC 5952 canonical text form.
    public var description: String {
        var words: [UInt16] = []
        for shift in stride(from: 48, through: 0, by: -16) { words.append(UInt16((hi >> UInt64(shift)) & 0xffff)) }
        for shift in stride(from: 48, through: 0, by: -16) { words.append(UInt16((lo >> UInt64(shift)) & 0xffff)) }

        // Longest run of zero words, leftmost wins ties; runs of one are not
        // compressed (RFC 5952 §4.2.2).
        var bestStart = -1
        var bestLength = 0
        var runStart = -1
        var runLength = 0
        for (index, word) in words.enumerated() {
            if word == 0 {
                if runStart < 0 { runStart = index }
                runLength += 1
                if runLength > bestLength {
                    bestStart = runStart
                    bestLength = runLength
                }
            } else {
                runStart = -1
                runLength = 0
            }
        }

        if bestLength >= 2 {
            let head = words[0..<bestStart].map { String($0, radix: 16) }.joined(separator: ":")
            let tail = words[(bestStart + bestLength)...].map { String($0, radix: 16) }.joined(separator: ":")
            return "\(head)::\(tail)"
        }
        return words.map { String($0, radix: 16) }.joined(separator: ":")
    }

    public var isUnspecified: Bool { hi == 0 && lo == 0 }
    public var isLoopback: Bool { hi == 0 && lo == 1 }
    /// ff00::/8
    public var isMulticast: Bool { (hi >> 56) == 0xff }
    /// fe80::/10
    public var isLinkLocal: Bool { (hi >> 54) == 0x3fa }
    /// The address with all bits beyond `prefix` cleared.
    public func masked(prefix: Int) -> IPv6Address {
        guard (0...128).contains(prefix) else { return self }
        if prefix >= 128 { return self }
        if prefix == 0 { return IPv6Address(hi: 0, lo: 0) }
        if prefix <= 64 {
            let mask: UInt64 = prefix == 0 ? 0 : ~UInt64(0) << (64 - prefix)
            return IPv6Address(hi: hi & mask, lo: 0)
        }
        let mask: UInt64 = ~UInt64(0) << (128 - prefix)
        return IPv6Address(hi: hi, lo: lo & mask)
    }

    /// The address with its low 64 bits (the /64 interface ID) replaced.
    public func replacingInterfaceID(_ interfaceID: UInt64) -> IPv6Address {
        IPv6Address(hi: hi, lo: interfaceID)
    }

    /// The canonical form of `string`, or nil if it isn't a valid IPv6
    /// address. Call at every boundary that writes an address to storage.
    public static func canonicalize(_ string: String) -> String? {
        IPv6Address(string)?.description
    }

    /// The modified-EUI-64 link-local address a guest derives from its MAC
    /// (flip the universal/local bit, insert ff:fe). Needed in OVN
    /// port_security so the guest's NDP and DHCPv6-client traffic — sourced
    /// from the link-local address — is not dropped.
    public static func linkLocalEUI64(fromMAC mac: String) -> IPv6Address? {
        let parts = mac.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard part.count == 2, let byte = UInt8(part, radix: 16) else { return nil }
            bytes.append(byte)
        }
        var lo: UInt64 = 0
        let eui: [UInt8] = [bytes[0] ^ 0x02, bytes[1], bytes[2], 0xff, 0xfe, bytes[3], bytes[4], bytes[5]]
        for byte in eui { lo = (lo << 8) | UInt64(byte) }
        return IPv6Address(hi: 0xfe80_0000_0000_0000, lo: lo)
    }

    /// A fresh RFC 4193 unique-local /64: `fd` + random 40-bit global ID
    /// (subnet ID 0). Randomness is the point — it keeps prefixes
    /// collision-resistant if networks are ever peered — so a fixed prefix
    /// must never replace this. `randomGlobalID` is injectable for tests.
    ///
    /// Never lands inside `NetworkResolverEndpoint.v6Space`, the ULA space
    /// Strato's own link-local services are drawn from (instance metadata and
    /// the per-network resolvers). An operator who types such a subnet is
    /// rejected at the API, so generating one — ~1 in 2^24 — would mint a
    /// network that validation would refuse to touch again, publish a
    /// localport inside tenant space, and turn the metadata security-group
    /// carve-out into a non-overridable allow to a tenant address (STR-186).
    /// A collision is *nudged* out of the way rather than redrawn: a redraw
    /// loop would never terminate on an injected constant, and the
    /// neighbouring prefix is just as good a ULA. Flipping the lowest global-ID
    /// bit the reserved prefix covers is what moves it. A ULA reservation must
    /// be at least a /9 for any global-ID bit to sit outside it; `v6Space` is a
    /// /32.
    public static func makeULASubnet64(randomGlobalID: (() -> UInt64)? = nil) -> IPv6CIDR {
        makeULASubnet64(
            globalID: randomGlobalID?() ?? UInt64.random(in: 0...UInt64.max),
            avoiding: NetworkResolverEndpoint.v6SpaceCIDR)
    }

    /// Deterministic seam for testing the nudge independently of the current
    /// service-space prefix. Kept internal because callers should always avoid
    /// `NetworkResolverEndpoint.v6SpaceCIDR`.
    static func makeULASubnet64(globalID: UInt64, avoiding reserved: IPv6CIDR) -> IPv6CIDR {
        func subnet(globalID: UInt64) -> IPv6CIDR {
            IPv6CIDR(base: IPv6Address(hi: (0xfd << 56) | ((globalID & 0xff_ffff_ffff) << 16), lo: 0), prefix: 64)
        }
        let candidate = subnet(globalID: globalID)
        guard reserved.overlaps(candidate) else { return candidate }

        // /8 reserves every RFC 4193 locally assigned ULA this generator can
        // produce, so no global-ID nudge could satisfy that contract.
        precondition(reserved.prefix >= 9, "ULA reservation leaves no global-ID bit available for a nudge")
        let lowestCoveredGlobalIDBit = max(0, 48 - reserved.prefix)
        return subnet(globalID: globalID ^ (1 << UInt64(lowestCoveredGlobalIDBit)))
    }
}

/// An IPv6 network in CIDR notation. `base` is the address as written (not
/// masked); use `networkAddress` for the masked form. `description` is
/// canonical (RFC 5952 address + prefix).
public struct IPv6CIDR: CustomStringConvertible, Equatable, Sendable {
    public let base: IPv6Address
    public let prefix: Int

    public init(base: IPv6Address, prefix: Int) {
        self.base = base
        self.prefix = prefix
    }

    public init?(_ string: String) {
        let parts = string.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
            let base = IPv6Address(String(parts[0])),
            let prefix = strictDecimal(parts[1], upTo: 128)
        else {
            return nil
        }
        self.base = base
        self.prefix = prefix
    }

    public var networkAddress: IPv6Address {
        base.masked(prefix: prefix)
    }

    public var description: String {
        "\(networkAddress)/\(prefix)"
    }

    public func contains(_ address: IPv6Address) -> Bool {
        address.masked(prefix: prefix) == base.masked(prefix: prefix)
    }

    public func overlaps(_ other: IPv6CIDR) -> Bool {
        let narrow = Swift.min(prefix, other.prefix)
        return base.masked(prefix: narrow) == other.base.masked(prefix: narrow)
    }

    /// The first host address (conventionally the gateway), e.g.
    /// fd12:3456:789a::/64 → fd12:3456:789a::1. Meaningful for the /64
    /// tenant prefixes we allocate from; not defined for prefix 128.
    public var firstHost: IPv6Address {
        IPv6Address(hi: networkAddress.hi, lo: networkAddress.lo | 1)
    }
}

// MARK: - Router MACs

/// The MAC address of the router port on a network that was created without IPv4.
///
/// Other networks' router ports have one derived from their IPv4 gateway. This
/// one comes from the network's ID, so it stays when the network gets an IPv4
/// subnet. Guests keep the IPv6 default route that leads to it.
public enum NetworkRouterMAC {
    /// `02:` marks a locally administered address. The agent uses `02:00` to
    /// `02:05` for its other ports.
    public static func make(networkId: UUID) -> String {
        let bytes = networkId.uuid
        return String(format: "02:06:%02x:%02x:%02x:%02x", bytes.0, bytes.1, bytes.2, bytes.3)
    }
}
