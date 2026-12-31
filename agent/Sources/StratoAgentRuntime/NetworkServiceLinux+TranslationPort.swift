import StratoAgentCore
import StratoShared

#if os(Linux)
import SwiftOVN
#endif

extension NetworkServiceLinux {
    var usesTranslationBridge: Bool {
        siteUplink?.uplinkType == .lan && siteUplink?.translation.managed == true
    }

    #if os(Linux)
    private static var translationIDs: [String: String] {
        [managedKey: managedValue, externalRoleKey: translationRoleValue]
    }

    /// The existing uplink decides both priorities and two-host failover.
    func mirrorGateway(key: String, targets: [GatewayChassisTarget]) async throws {
        let name = NAT64.Port(key: key).name
        guard let port = try await ovnManager?.getLogicalRouterPort(named: name) else { return }
        let existing = try await gatewayChassisBindings(of: port)
        try await apply(GatewayChassisPlan.steps(targets: targets, existing: existing), toPort: name)
    }

    func gatewayReference(_ name: String) async throws -> String? {
        guard usesTranslationBridge else { return nil }
        guard let port = try await ovnManager?.getLogicalRouterPort(named: name),
            let id = port.uuid, !(port.gateway_chassis ?? []).isEmpty
        else { throw NetworkError.ovnError("Waiting for a gateway chassis on \(name)") }
        return id
    }

    func reconcileTranslationPort(_ router: DesiredRouter) async throws {
        guard let ovnManager else { throw NetworkError.notConnected("OVN manager not connected") }
        let port = NAT64.Port(key: router.routerKey)
        // Remove drifted routes only if they belong to this reconciler.
        let routes = try await staticRoutes(onRouter: router.name).filter {
            Self.isManaged($0.external_ids) && $0.external_ids?[Self.externalRoleKey] == Self.translationRoleValue
        }
        let keep = routes.first {
            $0.ip_prefix == NAT64.prefix && $0.nexthop == NAT64.gateway && $0.output_port == port.name
        }
        for route in routes where route.uuid != keep?.uuid {
            if let uuid = route.uuid { try await ovnManager.deleteStaticRoute(uuid: uuid) }
        }
        if let existing = try await ovnManager.getLogicalSwitch(named: NAT64.switchName) {
            guard Self.isManaged(existing.external_ids),
                existing.external_ids?[Self.externalRoleKey] == Self.translationRoleValue
            else { throw NetworkError.invalidConfiguration("The OVN switch ls-nat64 is already in use") }
        } else {
            _ = try await ovnManager.createLogicalSwitch(
                OVNLogicalSwitch(name: NAT64.switchName, external_ids: Self.translationIDs))
        }
        try await ensureExternalSwitchPort(
            OVNLogicalSwitchPort(
                name: NAT64.localnetPortName, portType: "localnet",
                options: ["network_name": NAT64.physnet], addresses: ["unknown"], external_ids: Self.translationIDs),
            onSwitch: NAT64.switchName)
        try await ensureRouterPort(
            name: port.name, mac: port.mac, cidrs: [port.address + "/64"], switchName: NAT64.switchName,
            switchPortName: port.peer, router: router.name)
        guard let external = try await ovnManager.getLogicalRouterPort(named: router.externalRouterPortName)
        else { throw NetworkError.ovnError("The project router has no external port") }
        let targets = try await gatewayChassisBindings(of: external).map(\.target)
        try await mirrorGateway(key: router.routerKey, targets: targets)
        _ = try await gatewayReference(port.name)
        if keep == nil {
            _ = try await ovnManager.createStaticRoute(
                OVNLogicalRouterStaticRoute(
                    ip_prefix: NAT64.prefix, nexthop: NAT64.gateway,
                    output_port: port.name, external_ids: Self.translationIDs), onRouter: router.name)
        }
    }

    func reconcileTranslationSNAT(_ router: DesiredRouter, subnet: String, rules: [OVNNAT]) async throws {
        guard let ovnManager else { throw NetworkError.notConnected("OVN manager not connected") }
        let port = NAT64.Port(key: router.routerKey)
        let id = try await gatewayReference(port.name)
        var found = false
        for rule in rules
        where rule.logical_ip == subnet && rule.natType == "snat" && Self.isManaged(rule.external_ids)
            && rule.external_ids?[Self.externalRoleKey] == Self.translationRoleValue
        {
            if !found, id != nil, rule.gateway_port == id, rule.external_ip == port.address {
                found = true
            } else if let uuid = rule.uuid {
                try await ovnManager.deleteNATRule(uuid: uuid)
            }
        }
        guard let id, !found else { return }
        _ = try await ovnManager.createNATRule(
            OVNNAT(
                natType: "snat", external_ip: port.address, logical_ip: subnet,
                external_ids: Self.translationIDs, gateway_port: id), onRouter: router.name)
    }
    #endif
}
