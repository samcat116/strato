import Foundation
import StratoAgentCore
import StratoShared

#if os(Linux)
import Glibc
import NIOCore
import SwiftOVN

/// What a move to the uplink switch needs to know about the data path.
protocol UplinkPath: Sendable {
    /// Return once OVN has put the northbound database's current content into
    /// effect on the host that is `router`'s gateway. The result is the workload
    /// ports that a host is serving.
    func waitUntilApplied(for router: DesiredRouter) async throws -> Set<String>
    /// The targets that answer on the provider network, as seen from `bridge`.
    func answering(
        _ targets: [UplinkProbeTarget], bridge: String, vlan: UInt16?
    ) async throws -> Set<UplinkProbeTarget>
}

struct OVNUplinkPath: UplinkPath {
    let northbound: OVNManager
    let southbound: OVNManager

    func waitUntilApplied(for router: DesiredRouter) async throws -> Set<String> {
        let target = try await northbound.waitForNorthd(timeout: .seconds(5))
        let gatewayPort = "cr-\(router.externalRouterPortName)"
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            let bindings = try await southbound.getPortBindings()
            if let gateway = bindings.first(where: { $0.logical_port == gatewayPort })?.chassis,
                try await southbound.getChassisPrivate().contains(where: {
                    $0.chassis == gateway && ($0.nb_cfg ?? 0) >= target
                })
            {
                return Set(bindings.filter { $0.chassis != nil }.map(\.logical_port))
            }
            try await Task.sleep(for: .milliseconds(200))
        } while ContinuousClock.now < deadline
        throw NetworkError.ovnError("the gateway host of \(router.name) did not apply the change in time")
    }

    /// The bridge is where the router's traffic enters and leaves OVN. A probe
    /// from there passes everything that changes when a router moves, and doesn't
    /// depend on the provider network or its gateway.
    func answering(
        _ targets: [UplinkProbeTarget], bridge: String, vlan: UInt16?
    ) async throws -> Set<UplinkProbeTarget> {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try Self.probe(targets, on: bridge, vlan: vlan) })
            }
        }
    }

    private static func probe(
        _ targets: [UplinkProbeTarget], on interface: String, vlan: UInt16?
    ) throws -> Set<UplinkProbeTarget> {
        let arp = UInt16(0x0806).bigEndian
        let index = if_nametoindex(interface)
        guard index != 0,
            let address = try? String(contentsOfFile: "/sys/class/net/\(interface)/address", encoding: .utf8),
            let source = MACAddress(address.trimmingCharacters(in: .whitespacesAndNewlines))
        else { throw NetworkError.ovsError("the provider bridge \(interface) has no network interface") }

        let descriptor = socket(AF_PACKET, Int32(SOCK_RAW.rawValue), Int32(arp))
        guard descriptor >= 0 else { throw failure("open a socket on", interface) }
        defer { close(descriptor) }
        // struct sockaddr_ll, which Glibc's Swift module leaves out: family,
        // protocol, interface, and 12 bytes that bind() ignores.
        var link = [UInt8]()
        withUnsafeBytes(of: UInt16(AF_PACKET)) { link += $0 }
        withUnsafeBytes(of: arp) { link += $0 }
        withUnsafeBytes(of: Int32(index)) { link += $0 }
        link += [UInt8](repeating: 0, count: 12)
        let bound = link.withUnsafeBytes {
            bind(descriptor, $0.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t($0.count))
        }
        guard bound == 0 else { throw failure("listen on", interface) }

        var waiting = Set(targets)
        for _ in 0..<3 where !waiting.isEmpty {
            for target in waiting {
                guard let request = ARPProbe.request(for: target, from: source, vlan: vlan) else { continue }
                guard send(descriptor, request, request.count, 0) == request.count else {
                    throw failure("send on", interface)
                }
            }
            let deadline = ContinuousClock.now + .milliseconds(300)
            while !waiting.isEmpty {
                let left = (deadline - .now) / .milliseconds(1)
                var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                guard left > 0, poll(&poller, 1, Int32(left.rounded(.up))) > 0 else { break }
                var frame = [UInt8](repeating: 0, count: 128)
                let count = recv(descriptor, &frame, frame.count, Int32(MSG_DONTWAIT))
                guard count > 0 else { continue }
                waiting = waiting.filter { !ARPProbe.isReply(frame.prefix(count), from: $0) }
            }
        }
        return Set(targets).subtracting(waiting)
    }

    private static func failure(_ action: String, _ interface: String) -> NetworkError {
        let hint = errno == ENETDOWN ? ". Bring it up with `ip link set \(interface) up`" : ""
        return .ovsError(
            "cannot \(action) the provider bridge \(interface): \(String(cString: strerror(errno)))\(hint)")
    }
}
#endif
