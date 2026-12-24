import Foundation
import Logging
import StratoAgentCore

#if os(Linux)
import SwiftOVN
#endif

/// Which hosts carry the outbound traffic of the project routers (STR-438).
/// `GatewayChassisPlan` decides.
extension NetworkServiceLinux {
    #if os(Linux)
    /// Bind the router's external port to its gateway hosts. Only the site's
    /// network controller reaches this.
    func ensureGatewayChassis(for router: DesiredRouter) async throws {
        try await ensureGatewayChassis(for: router, networkController: try await localChassisSystemID())
    }

    func ensureGatewayChassis(for router: DesiredRouter, networkController: String) async throws {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        let portName = router.externalRouterPortName
        guard let port = try await ovnManager.getLogicalRouterPort(named: portName) else {
            throw NetworkError.ovnError(
                "external router port \(portName) not found while binding its gateway chassis")
        }
        let existing = try await gatewayChassisBindings(of: port)
        let siteHosts = siteUplink?.gatewayChassisNames
        guard
            let targets = GatewayChassisPlan.targets(
                routerKey: router.uplinkAddress == nil ? nil : router.routerKey, siteHosts: siteHosts,
                networkController: networkController, existing: existing)
        else {
            logger.warning(
                "No gateway host of this site is usable; leaving the router's gateway where it is",
                metadata: ["router": .string(router.name)])
            return
        }
        let steps = GatewayChassisPlan.steps(targets: targets, existing: existing)
        for step in steps {
            switch step {
            case .delete(let uuid):
                try await ovnManager.deleteGatewayChassis(uuid: uuid)
            case .update(let uuid, let target):
                try await ovnManager.updateGatewayChassis(uuid: uuid, Self.gatewayChassis(target, onPort: portName))
            case .create(let target):
                _ = try await ovnManager.createGatewayChassis(
                    Self.gatewayChassis(target, onPort: portName), onRouterPort: portName)
            }
        }
        if !steps.isEmpty {
            logger.info(
                "Changed the gateway hosts of a router",
                metadata: [
                    "router": .string(router.name),
                    "chassis": .string(targets.map(\.chassisName).joined(separator: ", ")),
                ])
        }
    }

    private static func gatewayChassis(_ target: GatewayChassisTarget, onPort portName: String) -> OVNGatewayChassis {
        var externalIDs = [managedKey: managedValue]
        if target.isFromSite { externalIDs[gatewaySourceKey] = gatewaySourceSite }
        return OVNGatewayChassis(
            name: OVNNaming.gatewayChassisName(portName: portName, chassis: target.chassisName),
            chassis_name: target.chassisName, priority: target.priority, external_ids: externalIDs)
    }

    /// On rows that come from the site's gateway hosts, so that they aren't taken
    /// for the binding of another host's own `[ovn_uplink]`.
    private static let gatewaySourceKey = "strato-gateway-source"
    private static let gatewaySourceSite = "site"

    func gatewayChassisBindings(of port: OVNLogicalRouterPort) async throws -> [GatewayChassisBinding] {
        let refs = Set(port.gateway_chassis ?? [])
        guard let ovnManager, !refs.isEmpty else { return [] }
        return try await ovnManager.getGatewayChassis().compactMap { row in
            guard let uuid = row.uuid, refs.contains(uuid) else { return nil }
            return GatewayChassisBinding(
                uuid: uuid, managed: Self.isManaged(row.external_ids),
                target: GatewayChassisTarget(
                    chassisName: row.chassis_name, priority: row.priority,
                    isFromSite: row.external_ids?[Self.gatewaySourceKey] == Self.gatewaySourceSite))
        }
    }
    #endif

    /// Read for every report rather than kept from the last sync, because OVN
    /// moves a gateway without the agent.
    func currentGateways() async -> [UUID: String] {
        #if os(Linux)
        guard topologyAuthority, !uplinkPortNames.isEmpty,
            let ports = try? await ovnManager?.getLogicalRouterPorts()
        else { return [:] }
        let chassis = Dictionary(
            ports.compactMap { port in port.status?["hosting-chassis"].map { (port.name, $0) } },
            uniquingKeysWith: { first, _ in first })
        return uplinkPortNames.compactMapValues { chassis[$0] }
        #else
        return [:]
        #endif
    }
}
