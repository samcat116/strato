import Foundation
import Logging
import StratoShared
import StratoAgentCore

#if os(Linux)
import SwiftOVN
#endif

#if os(Linux)
// MARK: - Native OVN Load Balancers (STR-28)

extension NetworkServiceLinux: LoadBalancerActuator {
    static var loadBalancerIDKey: String { "strato-load-balancer-id" }
    static var loadBalancerNetworkIDKey: String { "strato-network-id" }
    static var loadBalancerGenerationKey: String { "strato-generation" }
    static var loadBalancerDisplayNameKey: String { "strato-display-name" }
    static var loadBalancerListenerIDKey: String { "strato-listener-id" }
    static var waitingBackendsKey: String { "strato-waiting-backends" }

    func observeManagedLoadBalancers() async throws -> [ManagedLoadBalancerObservation] {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        let loadBalancers = try await ovnManager.getLoadBalancers()
        let switches = try await ovnManager.getLogicalSwitches()
        let routers = try await ovnManager.getLogicalRouters()
        var observations: [ManagedLoadBalancerObservation] = []
        for row in loadBalancers {
            guard Self.isManaged(row.external_ids),
                let rowUUID = row.uuid,
                let rawID = row.external_ids?[Self.loadBalancerIDKey],
                let ownerID = UUID(uuidString: rawID)
            else { continue }
            observations.append(
                ManagedLoadBalancerObservation(
                    rowUUID: rowUUID,
                    ownerID: ownerID,
                    networkID: row.external_ids?[Self.loadBalancerNetworkIDKey].flatMap {
                        UUID(uuidString: $0)
                    },
                    switchNames: Set(
                        switches.filter { ($0.loadBalancer ?? []).contains(rowUUID) }.map(\.name)),
                    routerNames: Set(
                        routers.filter { ($0.load_balancer ?? []).contains(rowUUID) }.map(\.name))))
        }
        return observations
    }

    func ensureLoadBalancer(
        _ desired: DesiredLoadBalancer,
        outsideAddresses: [String],
        networkID: UUID,
        routerName: String,
        switchNames: Set<String>,
        existing: ManagedLoadBalancerObservation?
    ) async throws -> String {
        try desired.validateProtocol()
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }

        var current: OVNLoadBalancer?
        if let existing {
            current = try await ovnManager.getLoadBalancers().first { $0.uuid == existing.rowUUID }
        }
        let admission = await backendAdmission(for: desired, current: current)
        let rowUUID: String
        if let uuid = current?.uuid {
            rowUUID = uuid
        } else {
            rowUUID = try await ovnManager.createLoadBalancer(
                Self.makeLoadBalancerRow(
                    desired, outsideAddresses: outsideAddresses, admission: admission, healthChecks: [],
                    externalIDs: Self.loadBalancerExternalIDs(desired, networkID: networkID)))
        }

        let currentSwitches = existing?.switchNames ?? []
        let currentRouters = existing?.routerNames ?? []
        for name in switchNames.subtracting(currentSwitches).sorted() {
            try await ovnManager.attachLoadBalancer(uuid: rowUUID, toSwitch: name)
        }
        if !currentRouters.contains(routerName) {
            try await ovnManager.attachLoadBalancer(uuid: rowUUID, toRouter: routerName)
        }

        // Only now, because a load balancer with health checks must be on the router.
        // Otherwise OVN checks from a MAC address of its own and answers ARP requests
        // for the gateway's address with it, and the backends lose their gateway.
        let placement = WatchedLoadBalancer(
            desired: desired, outsideAddresses: outsideAddresses, networkID: networkID, rowUUID: rowUUID,
            admission: admission)
        try await writeLoadBalancer(placement, over: current, manager: ovnManager)
        loadBalancersWithWaitingBackends[validatedProtocolUUID(desired.id)] =
            admission.waiting.isEmpty ? nil : placement

        for name in currentSwitches.subtracting(switchNames).sorted() {
            try await ovnManager.detachLoadBalancer(uuid: rowUUID, fromSwitch: name)
        }
        for name in currentRouters.subtracting([routerName]).sorted() {
            try await ovnManager.detachLoadBalancer(uuid: rowUUID, fromRouter: name)
        }
        checkedLoadBalancers[validatedProtocolUUID(desired.id)] =
            LoadBalancerBackendHealthMapper.needsWatch(desired) ? desired : nil
        return rowUUID
    }

    /// Writes the health checks and then the row, which drops the checks that are no
    /// longer wanted. In that order, a backend that moves to the listeners keeps its
    /// check all the time. Without one OVN would forget the result.
    func writeLoadBalancer(
        _ placement: WatchedLoadBalancer, over current: OVNLoadBalancer?, manager: OVNManager
    ) async throws {
        let wanted = Self.makeLoadBalancerRow(
            placement.desired, outsideAddresses: placement.outsideAddresses, admission: placement.admission,
            healthChecks: try await ensureHealthChecks(for: placement, manager: manager),
            externalIDs: Self.loadBalancerExternalIDs(placement.desired, networkID: placement.networkID))
        if let current, Self.loadBalancerRow(current, matches: wanted) { return }
        try await manager.updateLoadBalancer(uuid: placement.rowUUID, wanted)
    }

    func observeBackendHealth(
        for desired: DesiredLoadBalancer
    ) async throws -> [ObservedLoadBalancerBackend] {
        try desired.validateProtocol()
        guard desired.healthCheck.enabled else {
            return desired.backends.values.map {
                ObservedLoadBalancerBackend(id: validatedProtocolUUID($0.id), healthStatus: .unknown)
            }
        }
        return LoadBalancerBackendHealthMapper.map(
            desired: desired, monitors: try await serviceMonitors(), observedAt: Date())
    }

    func serviceMonitors() async throws -> [LoadBalancerServiceMonitorObservation] {
        try await ensureSouthboundConnection()
        guard let ovnSouthboundManager else {
            throw NetworkError.notConnected(
                "OVN Southbound manager is not connected; cannot read Service_Monitor")
        }
        return try await ovnSouthboundManager.getServiceMonitors().map {
            LoadBalancerServiceMonitorObservation(
                monitorType: $0.monitorType,
                ipAddress: $0.ip,
                port: $0.port,
                protocolName: $0.protocolType,
                logicalPort: $0.logical_port,
                sourceIP: $0.src_ip,
                status: $0.status)
        }
    }

    func removeLoadBalancer(_ observed: ManagedLoadBalancerObservation) async throws {
        guard let ovnManager else {
            throw NetworkError.notConnected("OVN manager not connected")
        }
        // Switches and routers let go of it by themselves. Detaching it first would
        // leave its health checks without a router (see `ensureLoadBalancer`).
        try await ovnManager.deleteLoadBalancer(uuid: observed.rowUUID)
    }

    /// Creates and updates the checks that the row needs, and returns them. OVN deletes
    /// a check that no row names, so the write of the row takes care of the others.
    private func ensureHealthChecks(
        for placement: WatchedLoadBalancer, manager: OVNManager
    ) async throws -> [String] {
        let desired = placement.desired
        guard desired.healthCheck.enabled else { return [] }
        // OVN finds the check of an address and port by comparing `vip`.
        let byVIP = Dictionary(
            grouping: try await manager.getLoadBalancerHealthChecks().filter {
                Self.isManaged($0.external_ids)
                    && $0.external_ids?[Self.loadBalancerIDKey] == desired.id
            }, by: \.vip)
        let options = [
            "interval": String(desired.healthCheck.intervalSeconds),
            "timeout": String(desired.healthCheck.timeoutSeconds),
            "success_count": String(desired.healthCheck.successThreshold),
            "failure_count": String(desired.healthCheck.failureThreshold),
        ]
        var wanted: [(vip: String, externalIDs: [String: String])] = []
        let owner = [Self.managedKey: Self.managedValue, Self.loadBalancerIDKey: desired.id]
        for listener in desired.listeners.values {
            for address in [desired.vip] + placement.outsideAddresses {
                wanted.append(
                    (
                        "\(address):\(listener.port)",
                        owner.merging([Self.loadBalancerListenerIDKey: listener.id]) { $1 }
                    ))
            }
        }
        for vip in placement.admission.checkVIPs(for: desired).keys.sorted() {
            wanted.append((vip, owner))
        }

        var checks: [String] = []
        for (vip, externalIDs) in wanted {
            let check = OVNLoadBalancerHealthCheck(vip: vip, options: options, external_ids: externalIDs)
            let candidates = (byVIP[vip] ?? []).sorted { ($0.uuid ?? "") < ($1.uuid ?? "") }
            if let keep = candidates.first, let uuid = keep.uuid {
                if keep.options != options || keep.external_ids != externalIDs {
                    try await manager.updateLoadBalancerHealthCheck(uuid: uuid, check)
                }
                checks.append(uuid)
            } else {
                checks.append(
                    try await manager.createLoadBalancerHealthCheck(check, onLoadBalancer: placement.rowUUID))
            }
        }
        return checks.sorted()
    }

    static func loadBalancerExternalIDs(
        _ desired: DesiredLoadBalancer,
        networkID: UUID
    ) -> [String: String] {
        [
            managedKey: managedValue,
            loadBalancerIDKey: desired.id,
            loadBalancerNetworkIDKey: networkID.uuidString,
            loadBalancerGenerationKey: String(desired.generation),
            loadBalancerDisplayNameKey: desired.name,
        ]
    }

    static func makeLoadBalancerRow(
        _ desired: DesiredLoadBalancer,
        outsideAddresses: [String] = [],
        admission: LoadBalancerBackendAdmission = .open,
        healthChecks: [String],
        externalIDs: [String: String]
    ) -> OVNLoadBalancer {
        var vips: [String: String] = [:]
        for listener in desired.listeners.values {
            for address in [desired.vip] + outsideAddresses {
                vips["\(address):\(listener.port)"] = desired.backends.values
                    .filter { !admission.waiting.contains($0.ipAddress) }
                    .map { "\($0.ipAddress):\(listener.backendPort)" }
                    .joined(separator: ",")
            }
        }
        vips.merge(admission.checkVIPs(for: desired)) { listener, _ in listener }
        var externalIDs = externalIDs
        externalIDs[waitingBackendsKey] = admission.note
        var mappings: [String: String] = [:]
        for backend in desired.backends.values {
            guard backend.hasVmID, backend.hasNicIndex, backend.hasHealthCheckSourceIp
            else { continue }
            mappings[backend.ipAddress] =
                "\(OVNNaming.vmPortName(vmId: backend.vmID, nicIndex: Int(backend.nicIndex))):\(backend.healthCheckSourceIp)"
        }
        return OVNLoadBalancer(
            name: "strato-lb-\(desired.id.lowercased())",
            vips: vips,
            protocolType: desired.protocolName,
            health_check: healthChecks,
            ip_port_mappings: desired.healthCheck.enabled ? mappings : [:],
            // By default a router answers ARP only for addresses in its port's
            // subnet. A floating IP can come from another range, and at a routed
            // site the port's subnet is its own address alone.
            options: outsideAddresses.isEmpty ? [:] : ["neighbor_responder": "all"],
            external_ids: externalIDs)
    }

    static func loadBalancerRow(
        _ current: OVNLoadBalancer, matches wanted: OVNLoadBalancer
    ) -> Bool {
        current.name == wanted.name
            && current.vips == wanted.vips
            && current.protocolType == wanted.protocolType
            && Set(current.health_check ?? []) == Set(wanted.health_check ?? [])
            && (current.ip_port_mappings ?? [:]) == (wanted.ip_port_mappings ?? [:])
            && (current.selection_fields ?? []) == (wanted.selection_fields ?? [])
            && (current.options ?? [:]) == (wanted.options ?? [:])
            && current.external_ids == wanted.external_ids
    }
}
#endif
