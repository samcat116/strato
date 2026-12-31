import Foundation
import StratoShared

/// How far a router got in moving from its own external switch to the site's
/// uplink switch (STR-439). Kept in the external IDs of the router's own switch,
/// so another agent that becomes the network controller can carry on.
public struct UplinkMoveRecord: Equatable, Sendable {
    public enum State: String, Sendable {
        /// The router is on the uplink switch, and nobody has seen it work there
        /// yet. Its own switch stays until then.
        case checking
        /// The router was not moved, because the move could not have been
        /// checked or would have lost settings.
        case refused
        /// The router did not work on the uplink switch and is on its own again.
        case movedBack = "moved-back"
    }

    public var state: State
    /// The `uplink_move_attempt` this is about.
    public var attempt: UInt32
    /// The addresses that answered before the move, and so must after it.
    public var addresses: Set<String>
    public var error: String?

    public init(state: State, attempt: UInt32, addresses: Set<String> = [], error: String? = nil) {
        self.state = state
        self.attempt = attempt
        self.addresses = addresses
        self.error = error
    }

    private static let stateKey = "strato-uplink-move"
    private static let attemptKey = "strato-uplink-move-attempt"
    private static let addressesKey = "strato-uplink-move-addresses"
    private static let errorKey = "strato-uplink-move-error"
    public static let externalIDKeys = [stateKey, attemptKey, addressesKey, errorKey]

    public init?(externalIDs: [String: String]?) {
        guard let externalIDs, let state = externalIDs[Self.stateKey].flatMap(State.init),
            let attempt = externalIDs[Self.attemptKey].flatMap(UInt32.init)
        else { return nil }
        self.init(
            state: state, attempt: attempt,
            addresses: Set((externalIDs[Self.addressesKey] ?? "").split(separator: " ").map(String.init)),
            error: externalIDs[Self.errorKey])
    }

    public var externalIDs: [String: String] {
        var values = [Self.stateKey: state.rawValue, Self.attemptKey: String(attempt)]
        if !addresses.isEmpty { values[Self.addressesKey] = addresses.sorted().joined(separator: " ") }
        values[Self.errorKey] = error
        return values
    }
}

/// An address that a router should answer for on the provider network.
public struct UplinkProbeTarget: Hashable, Sendable {
    public let address: String
    public let mac: String
    /// The workload port whose host answers. Nil when the router's gateway does.
    public let logicalPort: String?
    /// Whether this is the router port's own address, not one that it translates.
    public let isRouterPort: Bool

    public init(address: String, mac: String, logicalPort: String? = nil, isRouterPort: Bool = false) {
        self.address = address
        self.mac = mac
        self.logicalPort = logicalPort
        self.isRouterPort = isRouterPort
    }
}

public enum UplinkSwitchMove {
    /// The router to move next, or nil when there is none for now.
    ///
    /// Routers that failed before go last, so one that keeps failing doesn't
    /// hold up the others. `records` are those of the whole site, also of routers
    /// that aren't candidates.
    public static func next(
        among candidates: [DesiredRouter], records: [String: UplinkMoveRecord]
    ) -> DesiredRouter? {
        let waiting = candidates.filter { router in
            guard let requested = router.uplinkMoveAttempt, router.uplinkAddress != nil, router.needsUplink,
                !router.usesUplinkSwitch, !isStopped(attempt: requested, records: records)
            else { return false }
            guard let record = records[router.routerKey], record.state != .checking else { return true }
            return record.attempt < requested
        }
        return waiting.first { records[$0.routerKey] == nil } ?? waiting.first
    }

    /// Whether a router had to be moved back in this attempt. Nothing else moves
    /// in it then: the cause may be the same for all of them.
    public static func isStopped(attempt: UInt32, records: [String: UplinkMoveRecord]) -> Bool {
        records.values.contains { $0.state == .movedBack && $0.attempt >= attempt }
    }

    /// Where to ask for `router`'s addresses: the one it has on the uplink
    /// first, then its floating IPs.
    public static func probeTargets(for router: DesiredRouter, uplinkAddress: String) -> [UplinkProbeTarget] {
        guard let routerMAC = OVNNaming.routerPortMAC(gateway: uplinkAddress) else { return [] }
        return [UplinkProbeTarget(address: uplinkAddress, mac: routerMAC, isRouterPort: true)]
            + router.dnatRules.map {
                UplinkProbeTarget(
                    address: $0.externalIP, mac: $0.externalMAC ?? routerMAC,
                    logicalPort: $0.externalMAC == nil ? nil : $0.logicalPort)
            }
    }
}

/// ARP probes (RFC 5227): requests from `0.0.0.0`, so that nobody stores the
/// sender. They go to the owner's MAC address instead of to everyone.
///
/// OVN answers for a router port's own address only when the sender is in the
/// port's subnet, unless IPv4 source NAT uses the address too. A project with only
/// IPv6 has none (#2282). So a request for such an address names that address as
/// its sender, the one that the router never looks up.
///
/// A request can carry a VLAN tag. Answers come without one, because the kernel
/// takes it off before it hands a frame to a socket.
public enum ARPProbe {
    private static let header: [UInt8] = [
        0x08, 0x06,  // EtherType ARP
        0x00, 0x01, 0x08, 0x00, 6, 4,  // Ethernet and IPv4, with their address lengths
    ]
    private static let frameSize = 42

    public static func request(
        for target: UplinkProbeTarget, from source: MACAddress, vlan: UInt16? = nil
    ) -> [UInt8]? {
        guard let address = IPv4Address(target.address), let mac = MACAddress(target.mac) else { return nil }
        var frame = bytes(mac) + bytes(source)
        if let vlan { frame += [0x81, 0x00, UInt8(vlan >> 8 & 0x0f), UInt8(vlan & 0xff)] }
        frame += header + [0x00, 0x01] + bytes(source) + (target.isRouterPort ? bytes(address) : [0, 0, 0, 0])
        frame += [UInt8](repeating: 0, count: 6) + bytes(address)
        return frame
    }

    /// Whether `frame` is an answer from the owner of `target`.
    public static func isReply(_ frame: some Collection<UInt8>, from target: UplinkProbeTarget) -> Bool {
        guard frame.count >= frameSize, let address = IPv4Address(target.address), let mac = MACAddress(target.mac)
        else { return false }
        let frame = [UInt8](frame.prefix(frameSize))
        return Array(frame[12..<20]) == header && frame[20..<22].elementsEqual([0x00, 0x02])
            && Array(frame[22..<28]) == bytes(mac) && Array(frame[28..<32]) == bytes(address)
    }

    /// Ask a directly attached upstream router whose MAC is not known yet.
    /// This is a fresh broadcast request, not a lookup in a possibly stale ARP cache.
    public static func upstreamRequest(
        for address: IPv4Address, from source: MACAddress, sourceAddress: IPv4Address
    ) -> [UInt8] {
        [UInt8](repeating: 0xff, count: 6) + bytes(source) + header + [0, 1] + bytes(source)
            + bytes(sourceAddress) + [UInt8](repeating: 0, count: 6) + bytes(address)
    }

    /// Count only a reply from the requested IPv4 address to this probe's
    /// actual peering-interface MAC and IPv4 address.
    public static func isUpstreamReply(
        _ frame: some Collection<UInt8>, from address: IPv4Address, to source: MACAddress,
        sourceAddress: IPv4Address
    ) -> Bool {
        guard frame.count >= frameSize else { return false }
        let frame = [UInt8](frame.prefix(frameSize))
        let ours = bytes(source)
        let theirs = Array(frame[22..<28])
        return Array(frame[12..<20]) == header && frame[20..<22].elementsEqual([0, 2])
            && frame[28..<32].elementsEqual(bytes(address)) && frame[32..<38].elementsEqual(ours)
            && frame[38..<42].elementsEqual(bytes(sourceAddress)) && frame[0..<6].elementsEqual(ours)
            && frame[6..<12].elementsEqual(theirs) && theirs != ours && theirs[0] & 1 == 0
            && theirs.contains(where: { $0 != 0 })
    }

    private static func bytes(_ address: IPv4Address) -> [UInt8] {
        withUnsafeBytes(of: address.raw.bigEndian, Array.init)
    }

    private static func bytes(_ mac: MACAddress) -> [UInt8] {
        mac.description.split(separator: ":").compactMap { UInt8($0, radix: 16) }
    }
}
