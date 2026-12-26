import Foundation
import Logging

#if os(Linux)
import SwiftOVN

/// Keeps OVN sending IPv6 router advertisements (STR-412).
///
/// `ovn-controller` sends them as long as the southbound row of a router's port
/// has the `ipv6_ra_*` options. When the NAT rules or load balancers of a router
/// change, `ovn-northd` 26.03.0 to 26.03.3 and 26.09.0 write that row again
/// without them, for every port of the router. Nothing brings them back until
/// `ovn-northd` computes everything again, and the guests on the router's networks
/// lose their IPv6 default route when it expires, up to 18 hours later. A change
/// to any router port makes `ovn-northd` start over.
///
/// This looks at the southbound database instead of following the writes that
/// cause it. That also repairs what happened before the agent started, and does
/// nothing with an OVN that has the fix (upstream commit 476ddc10a).
extension NetworkServiceLinux {
    static let advertisementRefreshKey = "strato-ra-refresh"

    /// Runs on every pass of the network controller. `ovn-northd` may not have
    /// handled this pass's own changes yet. The next pass, at most five minutes
    /// later, finds those.
    func restoreRouterAdvertisements() async {
        do {
            let ports = try await advertisingRouterPorts()
            guard !ports.isEmpty else { return }
            try await ensureSouthboundConnection()
            guard let ovnSouthboundManager else {
                throw NetworkError.notConnected("OVN Southbound manager is not connected")
            }
            let bindings = try await ovnSouthboundManager.getPortBindings()
            try await restoreRouterAdvertisements(
                of: ports,
                southboundOptions: Dictionary(
                    bindings.map { ($0.logical_port, $0.options ?? [:]) }, uniquingKeysWith: { first, _ in first }))
        } catch {
            // Guests keep their route for hours, so this can wait for the next pass.
            logger.warning(
                "Could not check that OVN sends IPv6 router advertisements",
                metadata: ["error": .string(error.localizedDescription)])
        }
    }

    /// `southboundOptions` has the options of each `Port_Binding`, by logical port.
    func restoreRouterAdvertisements(
        of ports: [OVNLogicalRouterPort], southboundOptions: [String: [String: String]]
    ) async throws {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        // A port without a southbound row is one that `ovn-northd` has yet to see.
        let silent = ports.filter { port in
            southboundOptions[port.name].map { $0["ipv6_ra_send_periodic"] != "true" } ?? false
        }
        // One port is enough, because `ovn-northd` then does all of them again.
        guard let port = silent.min(by: { $0.name < $1.name }), let uuid = port.uuid else { return }
        var externalIDs = port.external_ids ?? [:]
        // OVN has to see a different value each time.
        externalIDs[Self.advertisementRefreshKey] = String(
            (externalIDs[Self.advertisementRefreshKey].flatMap(UInt32.init) ?? 0) &+ 1)
        try await ovnManager.updateLogicalRouterPort(
            uuid: uuid,
            OVNLogicalRouterPort(
                name: port.name, mac: port.mac, networks: port.networks, enabled: port.enabled,
                external_ids: externalIDs))
        logger.info(
            "Made OVN send IPv6 router advertisements again",
            metadata: ["ports": .string(silent.map(\.name).sorted().joined(separator: " "))])
    }

    /// The managed router ports that should send advertisements.
    func advertisingRouterPorts() async throws -> [OVNLogicalRouterPort] {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        return try await ovnManager.getLogicalRouterPorts().filter {
            Self.isManaged($0.external_ids) && $0.ipv6_ra_configs?["send_periodic"] == "true"
        }
    }
}
#endif
