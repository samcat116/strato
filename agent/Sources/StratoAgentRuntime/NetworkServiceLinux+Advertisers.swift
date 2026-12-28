import Foundation
import Logging
import StratoAgentCore
import StratoShared

#if os(Linux)
import SwiftOVN

/// The routers through which each host of a routed site announces its own
/// addresses (STR-443). Only the site's network controller manages them.
extension NetworkServiceLinux {
    static let advertiserRoleValue = "advertiser"

    /// Whether a router, or a port of one, is none of the network plan's business.
    /// `observeTopology` leaves those out, or the plan would remove them.
    static func hasOwnReconciler(_ externalIDs: [String: String]?) -> Bool {
        isAdvertiser(externalIDs) || externalIDs?[externalRoleKey] == gatewayProbeRoleValue
    }

    /// Whether a router, or a port of one, belongs to an advertiser router.
    static func isAdvertiser(_ externalIDs: [String: String]?) -> Bool {
        externalIDs?[externalRoleKey] == advertiserRoleValue
    }

    private static let advertiserExternalIDs = [
        managedKey: managedValue, externalRoleKey: advertiserRoleValue,
    ]

    /// Give each host in `chassis` its advertiser router, and remove the others.
    /// Runs after the network topology, which creates the uplink switch.
    func reconcileAdvertiserRouters(site: DesiredSiteUplink?, chassis: [String]) async throws {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        let uplinkSwitch = try await ovnManager.getLogicalSwitch(named: OVNNaming.uplinkSwitchName)
        let switchPorts = try await ovnManager.getLogicalSwitchPorts()
        // Without a project's router on the switch there is nothing to announce.
        // The switch itself doesn't count, because `removeExternalSwitch` keeps it
        // for as long as the advertisers' ports are on it.
        let uplinkPorts = Self.isManaged(uplinkSwitch?.external_ids) ? Set(uplinkSwitch?.ports ?? []) : []
        let hasProjects = switchPorts.contains { port in
            port.portType == "router" && !Self.isAdvertiser(port.external_ids)
                && port.uuid.map(uplinkPorts.contains) == true
        }
        let desired = hasProjects ? AdvertiserRouter.desired(site: site, chassis: chassis) : []

        if !desired.isEmpty { try await checkOVNVersion() }
        let routers = try await ovnManager.getLogicalRouters()
        try await reconcileProjectAnnouncements(
            .init(desired.isEmpty ? [] : AnnouncedNetwork.list(from: site)), routers: routers)
        let existing = Dictionary(
            routers.filter { Self.isManaged($0.external_ids) && Self.isAdvertiser($0.external_ids) }
                .map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let ports = existing.isEmpty && desired.isEmpty ? [] : try await ovnManager.getLogicalRouterPorts()

        let wanted = Set(desired.map(\.name))
        for switchPort in switchPorts
        where Self.isAdvertiser(switchPort.external_ids)
            && !desired.contains(where: { $0.switchPortName == switchPort.name })
        {
            try await removeSwitchRouterPort(name: switchPort.name)
        }
        for name in existing.keys.sorted() where !wanted.contains(name) {
            // Takes the router's port with it.
            try await removeRouter(name: name)
            logger.info("Removed a host's advertiser router", metadata: ["router": .string(name)])
        }

        guard !desired.isEmpty else { return }
        let portsByName = Dictionary(ports.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let switchPortsByName = Dictionary(
            switchPorts.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for advertiser in desired {
            try await ensureAdvertiserRouter(
                advertiser, router: existing[advertiser.name], port: portsByName[advertiser.portName],
                switchPort: switchPortsByName[advertiser.switchPortName],
                switchPorts: Set(uplinkSwitch?.ports ?? []))
        }
        try await refreshAnnouncedPorts()
    }

    private func checkOVNVersion() async throws {
        if let version = try await centralOVNVersion().flatMap(SoftwareVersion.init(parsing:)),
            version < AdvertiserRouter.minimumOVN
        {
            throw NetworkError.invalidConfiguration(
                "Hosts at a routed site need OVN \(AdvertiserRouter.minimumOVN) or later to announce their "
                    + "addresses, and this site's central service runs \(version)")
        }
    }

    /// The version of the running `ovn-northd`, like `26.03.0-21.9.0-88.0-81.10`.
    func centralOVNVersion() async throws -> String? {
        try await ovnManager?.getNBGlobal()?.options?["northd_internal_version"]
    }

    /// Make OVN look again at which host each floating IP is on.
    ///
    /// `ovn-northd` 26.03 looks up a floating IP's port when it computes the
    /// announced routes, and doesn't do that again when the port is created or
    /// replaced later, such as when a VM starts. It then takes the floating IP to
    /// be on no host in particular, and every host announces it. A change to any
    /// router makes it compute the routes again. So the first advertiser router
    /// carries a value that changes with those ports.
    ///
    /// The network controller does this on every pass, and a host does it when it
    /// has created a port, which the controller wouldn't notice for minutes.
    func refreshAnnouncedPorts() async throws {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        let first = try await ovnManager.getLogicalRouters()
            .filter { Self.isManaged($0.external_ids) && Self.isAdvertiser($0.external_ids) }
            .min { $0.name < $1.name }
        guard let first, let uuid = first.uuid else { return }
        let floating = Set(try await ovnManager.getNATRules().compactMap(\.logical_port))
        let ports = floating.isEmpty ? [] : try await ovnManager.getLogicalSwitchPorts()
        let value = AdvertiserRouter.fingerprint(
            ofPorts: ports.filter { floating.contains($0.name) }.compactMap(\.uuid))
        guard first.external_ids?[Self.announcedPortsKey] != value else { return }
        try await ovnManager.updateLogicalRouter(
            uuid: uuid,
            OVNLogicalRouter(
                name: first.name,
                external_ids: Self.advertiserExternalIDs.merging([Self.announcedPortsKey: value]) { $1 }))
    }

    private static let announcedPortsKey = "strato-announced-ports"

    /// `refreshAnnouncedPorts` for a host that created a workload's port. The
    /// workload starts even if this fails: the network controller's next pass
    /// makes up for it.
    func refreshAnnouncedPorts(afterCreating portName: String) async {
        guard AdvertiserRouter.isNeeded(at: siteUplink) else { return }
        do {
            try await refreshAnnouncedPorts()
        } catch {
            logger.warning(
                "Could not refresh what the site's hosts announce after creating a port",
                metadata: ["portName": .string(portName), "error": .string(error.localizedDescription)])
        }
    }

    private func ensureAdvertiserRouter(
        _ advertiser: AdvertiserRouter, router: OVNLogicalRouter?, port: OVNLogicalRouterPort?,
        switchPort: OVNLogicalSwitchPort?, switchPorts: Set<String>
    ) async throws {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        if let router, let uuid = router.uuid {
            if router.options != advertiser.options {
                try await ovnManager.updateLogicalRouter(
                    uuid: uuid, OVNLogicalRouter(name: advertiser.name, options: advertiser.options))
            }
        } else {
            _ = try await ovnManager.createLogicalRouter(
                OVNLogicalRouter(
                    name: advertiser.name, options: advertiser.options, external_ids: Self.advertiserExternalIDs))
            logger.info("Added a host's advertiser router", metadata: ["router": .string(advertiser.name)])
        }
        let options = ["router-port": advertiser.portName]
        let isOnSwitch = switchPort?.uuid.map(switchPorts.contains) == true && switchPort?.options == options
        let isOnRouter = port?.uuid.map { router?.ports?.contains($0) == true } == true
        guard !isOnSwitch || !isOnRouter else { return }

        // The router's port has to be the last one OVN gets. `ovn-controller`
        // 26.03 only works out a router's routes when the router's own port
        // changes. If the switch's port comes later, the host claims it later too,
        // and may announce nothing until something else makes it look again.
        if port != nil { try await removeRouterPort(name: advertiser.portName) }
        if !isOnSwitch {
            if switchPort != nil { try await removeSwitchRouterPort(name: advertiser.switchPortName) }
            _ = try await ovnManager.createLogicalSwitchPort(
                OVNLogicalSwitchPort(
                    name: advertiser.switchPortName, portType: "router", options: options, addresses: ["router"],
                    external_ids: Self.advertiserExternalIDs),
                onSwitch: OVNNaming.uplinkSwitchName)
        }
        _ = try await ovnManager.createLogicalRouterPort(
            OVNLogicalRouterPort(
                name: advertiser.portName, mac: advertiser.mac, networks: [],
                external_ids: Self.advertiserExternalIDs),
            onRouter: advertiser.name)
    }

    /// Make each project's router announce the networks in `plan`, and no others.
    /// This also removes what the `[ovn_dynamic_routing]` of older agents set.
    private func reconcileProjectAnnouncements(
        _ plan: AnnouncedNetwork.RouterPlan, routers: [OVNLogicalRouter]
    ) async throws {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        let routers = routers.filter { Self.isManaged($0.external_ids) && !Self.hasOwnReconciler($0.external_ids) }
        guard !plan.isEmpty || routers.contains(where: \.dynamicRoutingEnabled) else { return }
        let portsByUUID = Dictionary(
            try await ovnManager.getLogicalRouterPorts().compactMap { port in port.uuid.map { ($0, port) } },
            uniquingKeysWith: { first, _ in first })
        for router in routers {
            guard let uuid = router.uuid else { continue }
            let ports = (router.ports ?? []).compactMap { portsByUUID[$0] }
            let options = AnnouncedNetwork.options(
                router.options, replacedBy: plan.options(forRouterWith: ports.map(\.name)))
            // The ports go first. The router's own option is what brings this
            // back after a failure halfway, and without a port's option the
            // router announces nothing.
            for port in ports {
                let options = AnnouncedNetwork.options(port.options, replacedBy: plan.options(forPort: port.name))
                guard options != port.options ?? [:], let portUUID = port.uuid else { continue }
                // An explicit empty map: a missing one would leave the column alone.
                try await ovnManager.updateLogicalRouterPort(
                    uuid: portUUID,
                    OVNLogicalRouterPort(name: port.name, mac: port.mac, networks: port.networks, options: options))
            }
            guard options != router.options ?? [:] else { continue }
            try await ovnManager.updateLogicalRouter(
                uuid: uuid, OVNLogicalRouter(name: router.name, options: options))
            logger.info(
                "Changed what a project's router announces",
                metadata: [
                    "router": .string(router.name),
                    "table": .string(options["dynamic-routing-vrf-id"] ?? "none"),
                ])
        }
    }
}
#endif
