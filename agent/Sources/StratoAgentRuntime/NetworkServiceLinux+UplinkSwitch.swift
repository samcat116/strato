import Foundation
import Logging
import StratoAgentCore

#if os(Linux)
import SwiftOVN

/// The switches between project routers and the provider network: one uplink
/// switch for the site (STR-436), or an external switch per router where the
/// routers have no uplink addresses of their own.
extension NetworkServiceLinux {
    /// Options every router on the uplink switch needs. OVN's defaults make each
    /// router keep an entry for every other router there, so the total grows with
    /// the square of the number of projects.
    static let uplinkSwitchRouterOptions = [
        // Ask for another router's MAC address when there is traffic for it,
        // instead of having northd write flows for each pair of routers.
        "dynamic_neigh_routers": "true",
        // Don't store the sender of every ARP request that reaches the switch.
        // A known neighbor whose MAC address changes is still updated.
        "always_learn_from_arp_request": "false",
        // Ask again for a neighbor that hasn't sent anything for two minutes. The
        // gateway's MAC address changes when a site becomes routed or stops being
        // it, and a router with a /32 address doesn't learn that from the ARP
        // request that announces it (STR-441).
        "mac_binding_age_threshold": "120",
    ]

    static func isExternal(_ logicalSwitch: OVNLogicalSwitch) -> Bool {
        let role = logicalSwitch.external_ids?[externalRoleKey]
        return role == externalRoleValue || role == uplinkRoleValue || role == translationRoleValue
    }

    /// The key of the router an external switch was made for. Nil for the uplink
    /// switch, which serves all of them.
    static func routerKey(ofExternalSwitch name: String) -> String? {
        let prefix = OVNNaming.externalSwitchName(routerKey: "")
        return name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : nil
    }

    /// The routers that reach the provider network through a switch of their own.
    /// Goes by where the router's port is, because an older agent also creates
    /// the switch for a router that is on the uplink switch.
    static func routerKeysOnOwnSwitch(switches: [OVNLogicalSwitch], ports: [OVNLogicalSwitchPort]) -> Set<String> {
        let portUUIDs = Dictionary(ports.map { ($0.name, $0.uuid) }, uniquingKeysWith: { first, _ in first })
        return Set(
            switches.compactMap { logicalSwitch in
                guard let key = routerKey(ofExternalSwitch: logicalSwitch.name),
                    let port = portUUIDs[OVNNaming.externalSwitchRouterPortName(routerKey: key)] ?? nil,
                    logicalSwitch.ports?.contains(port) == true
                else { return nil }
                return key
            })
    }

    static func uplinkMoves(switches: [OVNLogicalSwitch]) -> [String: UplinkMoveRecord] {
        Dictionary(
            switches.compactMap { logicalSwitch in
                guard let key = routerKey(ofExternalSwitch: logicalSwitch.name),
                    let record = UplinkMoveRecord(externalIDs: logicalSwitch.external_ids)
                else { return nil }
                return (key, record)
            }, uniquingKeysWith: { first, _ in first })
    }

    /// Ensure the switch that connects `router` to the provider network, and its
    /// localnet port. The role marker is how `observeTopology` tells it apart
    /// from tenant switches and from an operator's.
    func ensureExternalSwitch(for router: DesiredRouter, physnet: String) async throws {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        let name = router.externalSwitchName
        if let existing = try await ovnManager.getLogicalSwitch(named: name) {
            // Router keys make the other names unique; this one an operator may
            // have picked too.
            guard !router.usesUplinkSwitch || Self.isManaged(existing.external_ids) else {
                throw NetworkError.invalidConfiguration(
                    "OVN already has a logical switch named \(name) that Strato did not create. "
                        + "Rename it: Strato needs that name for the site's uplink switch")
            }
        } else {
            let externalSwitch = OVNLogicalSwitch(
                name: name,
                external_ids: [
                    Self.managedKey: Self.managedValue,
                    Self.externalRoleKey: router.usesUplinkSwitch ? Self.uplinkRoleValue : Self.externalRoleValue,
                    "description": router.usesUplinkSwitch
                        ? "Strato uplink switch" : "Strato external/provider switch",
                ])
            do {
                _ = try await ovnManager.createLogicalSwitch(externalSwitch)
            } catch {
                if try await ovnManager.getLogicalSwitch(named: name) == nil { throw error }
            }
        }
        try await ensureExternalSwitchPort(
            OVNLogicalSwitchPort(
                name: router.localnetPortName,
                portType: "localnet",
                options: ["network_name": physnet],
                addresses: ["unknown"],
                external_ids: [Self.managedKey: Self.managedValue]),
            onSwitch: name)
    }

    /// Ensure the router's gateway port and the switch port that connects it to
    /// its external switch.
    func ensureGatewayPort(for router: DesiredRouter, mac: String, cidrs: [String]) async throws {
        if router.usesUplinkSwitch {
            // Before the port exists, so OVN never sees the router without them.
            try await ensureUplinkSwitchOptions(onRouter: router.name)
        }
        // The switch port goes first when it is on the wrong switch: a router that
        // lost its own address takes the shared one below, which must not happen
        // while it is still next to other routers.
        let switchPort = OVNLogicalSwitchPort(
            name: router.externalSwitchRouterPortName,
            portType: "router",
            // `nat-addresses` announces floating IPs from the host they are on.
            // By default OVN announces only the router's own address, and the
            // provider network keeps sending a floating IP's traffic to the host
            // its VM left.
            options: ["router-port": router.externalRouterPortName, "nat-addresses": "router"],
            addresses: ["router"],
            external_ids: [Self.managedKey: Self.managedValue])
        try await ensureExternalSwitchPort(switchPort, onSwitch: router.externalSwitchName)
        try await ensureRouterPort(
            name: router.externalRouterPortName, mac: mac, cidrs: cidrs,
            switchName: router.externalSwitchName, switchPortName: router.externalSwitchRouterPortName,
            router: router.name)
    }

    /// Create `port`, move it here from another switch, or correct its options.
    /// Options that `port` doesn't name are left alone.
    func ensureExternalSwitchPort(_ port: OVNLogicalSwitchPort, onSwitch switchName: String) async throws {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        guard let existing = try await ovnManager.getLogicalSwitchPort(named: port.name), let uuid = existing.uuid
        else {
            _ = try await ovnManager.createLogicalSwitchPort(port, onSwitch: switchName)
            return
        }
        guard try await ovnManager.getLogicalSwitch(named: switchName)?.ports?.contains(uuid) == true else {
            try await ovnManager.deleteLogicalSwitchPort(uuid: uuid)
            _ = try await ovnManager.createLogicalSwitchPort(port, onSwitch: switchName)
            logger.info(
                "Moved a port to another external switch",
                metadata: ["port": .string(port.name), "switch": .string(switchName)])
            return
        }
        let options = (existing.options ?? [:]).merging(port.options ?? [:]) { _, desired in desired }
        if options != existing.options {
            try await ovnManager.updateLogicalSwitchPort(
                uuid: uuid, OVNLogicalSwitchPort(name: port.name, options: options, enabled: nil))
            logger.info("Updated the options of an external switch port", metadata: ["port": .string(port.name)])
        }
    }

    /// They stay on a router that later gets its own switch, where they make no
    /// difference.
    func ensureUplinkSwitchOptions(onRouter routerName: String) async throws {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        guard let router = try await ovnManager.getLogicalRouter(named: routerName), let uuid = router.uuid else {
            throw NetworkError.ovnError("logical router \(routerName) not found while connecting it to the uplink")
        }
        let options = (router.options ?? [:]).merging(Self.uplinkSwitchRouterOptions) { _, desired in desired }
        if options != router.options {
            try await ovnManager.updateLogicalRouter(uuid: uuid, OVNLogicalRouter(name: routerName, options: options))
        }
    }
}
#endif
