import Foundation
import Logging
import StratoShared

/// An owner-tagged OVN Load_Balancer row and the parents that currently
/// reference it. Names are observations only; resource identity is always the
/// Strato UUID in `ownerID`.
public struct ManagedLoadBalancerObservation: Sendable, Equatable {
    public let rowUUID: String
    public let ownerID: UUID
    /// The network that owns the VIP and therefore owns teardown convergence.
    /// Nil reads legacy rows created before the ownership tag existed.
    public let networkID: UUID?
    public let switchNames: Set<String>
    public let routerNames: Set<String>

    public init(
        rowUUID: String,
        ownerID: UUID,
        networkID: UUID? = nil,
        switchNames: Set<String> = [],
        routerNames: Set<String> = []
    ) {
        self.rowUUID = rowUUID
        self.ownerID = ownerID
        self.networkID = networkID
        self.switchNames = switchNames
        self.routerNames = routerNames
    }
}

/// The subset of an OVN Southbound `Service_Monitor` row needed to identify
/// and report one native load-balancer backend. Keeping this representation in
/// core makes the status mapping testable without linking SwiftOVN or running
/// an OVSDB server.
public struct LoadBalancerServiceMonitorObservation: Sendable, Equatable {
    public let monitorType: String?
    public let ipAddress: String
    public let port: Int
    public let protocolName: String?
    public let logicalPort: String?
    public let sourceIP: String?
    public let status: String?

    public init(
        monitorType: String? = nil,
        ipAddress: String,
        port: Int,
        protocolName: String? = nil,
        logicalPort: String? = nil,
        sourceIP: String? = nil,
        status: String?
    ) {
        self.monitorType = monitorType
        self.ipAddress = ipAddress
        self.port = port
        self.protocolName = protocolName
        self.logicalPort = logicalPort
        self.sourceIP = sourceIP
        self.status = status
    }
}

public enum LoadBalancerBackendHealthMapper {
    /// Only OVN logical ports with a probe source can produce a monitor.
    public static func needsWatch(_ desired: DesiredLoadBalancer) -> Bool {
        desired.healthCheck.enabled && !desired.listeners.values.isEmpty
            && desired.backends.values.contains { $0.hasVmID && $0.hasNicIndex && $0.hasHealthCheckSourceIp }
    }

    /// Merge a single Southbound snapshot into the last successful placements.
    /// A failed or expired read is absence of evidence, never an OVN "error".
    /// Keep timestamps fresh for routine reports without waking on every tick.
    public static func refresh(
        _ observations: inout [ObservedLoadBalancerState],
        watching: [UUID: DesiredLoadBalancer],
        monitors: [LoadBalancerServiceMonitorObservation]?,
        observedAt: Date
    ) -> Set<String> {
        var changed = Set<String>()
        for index in observations.indices {
            let old = observations[index]
            guard old.status == .active, let id = UUID(uuidString: old.id),
                let desired = watching[id], desired.generation == old.observedGeneration
            else { continue }
            let updated = map(desired: desired, monitors: monitors ?? [], observedAt: observedAt)
            guard old.backends.values.map(\.id) == updated.map(\.id) else { continue }
            if old.backends.values.map(\.healthStatus) != updated.map(\.healthStatus)
                || (monitors != nil && old.hasLastError)
            {
                changed.insert(old.id)
            }
            observations[index].backends.values = updated
            if monitors != nil { observations[index].clearLastError() }
        }
        return changed
    }

    /// Map materialized OVN service monitors to stable Strato backend ids. One
    /// backend can have a monitor per listener; any error/offline listener
    /// makes the backend unhealthy, while it is online only when every
    /// materialized listener monitor is online.
    public static func map(
        desired: DesiredLoadBalancer,
        monitors: [LoadBalancerServiceMonitorObservation],
        observedAt: Date
    ) -> [ObservedLoadBalancerBackend] {
        guard desired.healthCheck.enabled else {
            return desired.backends.values.map {
                ObservedLoadBalancerBackend(id: validatedProtocolUUID($0.id), healthStatus: .unknown)
            }
        }
        let backendPorts = Set(desired.listeners.values.map(\.backendPort))
        return desired.backends.values.map { backend in
            let matching = Self.monitors(monitors, of: backend, in: desired)
            guard !matching.isEmpty else {
                // ovn-northd has not materialized a monitor yet (or this is an
                // off-platform endpoint with no logical-port mapping).
                return ObservedLoadBalancerBackend(
                    id: validatedProtocolUUID(backend.id), healthStatus: .unknown)
            }
            let statuses = matching.compactMap { $0.status?.lowercased() }
            let health: ObservedLoadBalancerBackendHealth
            if statuses.contains("error") {
                health = .error
            } else if statuses.contains("offline") {
                health = .offline
            } else if backendPorts.allSatisfy({ backendPort in
                let portMonitors = matching.filter { $0.port == backendPort }
                return !portMonitors.isEmpty
                    && portMonitors.allSatisfy { $0.status?.lowercased() == "online" }
            }) {
                health = .online
            } else {
                health = .unknown
            }
            return ObservedLoadBalancerBackend(
                id: validatedProtocolUUID(backend.id), healthStatus: health, lastCheckedAt: observedAt)
        }
    }

    /// The monitors that OVN keeps for one backend, at most one for each of its ports.
    static func monitors(
        _ monitors: [LoadBalancerServiceMonitorObservation],
        of backend: DesiredLoadBalancerBackend, in desired: DesiredLoadBalancer
    ) -> [LoadBalancerServiceMonitorObservation] {
        let backendPorts = Set(desired.listeners.values.map(\.backendPort))
        let logicalPort =
            backend.hasVmID && backend.hasNicIndex
            ? OVNNaming.vmPortName(vmId: backend.vmID, nicIndex: Int(backend.nicIndex)) : nil
        return monitors.filter { monitor in
            (monitor.monitorType == nil || monitor.monitorType == "load-balancer")
                && monitor.ipAddress == backend.ipAddress
                && backendPorts.contains(Int64(monitor.port))
                && (monitor.protocolName == nil
                    || monitor.protocolName == desired.protocolName)
                && (logicalPort == nil || monitor.logicalPort == logicalPort)
                && (!backend.hasHealthCheckSourceIp
                    || monitor.sourceIP == backend.healthCheckSourceIp)
        }
    }
}

/// Native-library boundary for the pure authoritative LB reconciler. Linux
/// implements it with SwiftOVN; tests use an in-memory fake without linking
/// OVN or requiring an OVSDB daemon.
public protocol LoadBalancerActuator: Sendable {
    func observeManagedLoadBalancers() async throws -> [ManagedLoadBalancerObservation]
    /// `outsideAddresses` are the floating IPs that lead to the load balancer.
    /// It answers on them as it does on its own address.
    func ensureLoadBalancer(
        _ desired: DesiredLoadBalancer,
        outsideAddresses: [String],
        networkID: UUID,
        routerName: String,
        switchNames: Set<String>,
        existing: ManagedLoadBalancerObservation?
    ) async throws -> String
    /// Read Southbound `Service_Monitor` and map its endpoint rows back to the
    /// stable backend resource ids in this desired LB.
    func observeBackendHealth(
        for desired: DesiredLoadBalancer
    ) async throws -> [ObservedLoadBalancerBackend]
    func removeLoadBalancer(_ observed: ManagedLoadBalancerObservation) async throws
}

public struct LoadBalancerReconcileOutcome: Sendable {
    public let observations: [ObservedLoadBalancerState]?
    public let networkFailures: [ReconcileStepFailure]

    public init(
        observations: [ObservedLoadBalancerState]?,
        networkFailures: [ReconcileStepFailure] = []
    ) {
        self.observations = observations
        self.networkFailures = networkFailures
    }
}

public enum LoadBalancerReconciler {
    private struct Placement: Sendable {
        let desired: DesiredLoadBalancer
        let outsideAddresses: [String]
        let networkID: UUID
        let routerName: String
        let switchNames: Set<String>
    }

    /// Reconcile load balancers and retain failures that also block an owning
    /// network generation. The observations remain separate because active
    /// load balancers have their own control-plane rows; stale deleted rows do not.
    public static func reconcileWithOutcome(
        networks: [DesiredNetworkState],
        actuator: any LoadBalancerActuator,
        logger: Logger,
        protectedNetworkIDs: Set<UUID> = []
    ) async -> LoadBalancerReconcileOutcome {
        do {
            for network in networks { try network.validateProtocol() }
        } catch {
            return LoadBalancerReconcileOutcome(
                observations: nil, networkFailures: [stepFailure("validate desired load balancers", error: error)])
        }
        var placements: [UUID: Placement] = [:]
        for network in networks {
            for desired in network.loadBalancers.values {
                var switches = Set(
                    desired.backends.values.filter { $0.hasNetworkID }.map { validatedProtocolUUID($0.networkID) }.map {
                        OVNNaming.switchName(networkId: $0)
                    })
                // Attach to the VIP switch even before the first backend is
                // registered; clients on that switch must be able to reach it.
                switches.insert(OVNNaming.switchName(networkId: validatedProtocolUUID(network.networkID)))
                placements[validatedProtocolUUID(desired.id)] = Placement(
                    desired: desired,
                    outsideAddresses: outsideAddresses(of: desired, in: network),
                    networkID: validatedProtocolUUID(network.networkID),
                    routerName: OVNNaming.routerName(routerKey: network.routerKey),
                    switchNames: switches)
            }
        }

        let observed: [ManagedLoadBalancerObservation]
        do {
            observed = try await actuator.observeManagedLoadBalancers()
        } catch {
            logger.error(
                "Cannot observe managed OVN load balancers; skipping destructive reconciliation",
                metadata: ["error": .string(error.localizedDescription)])
            return LoadBalancerReconcileOutcome(
                observations: placements.values.map {
                    failure(for: $0.desired, error: error.localizedDescription)
                }.sorted { $0.id < $1.id },
                networkFailures: [stepFailure("observe managed load balancers", error: error)])
        }

        let observedByOwner = Dictionary(grouping: observed, by: \.ownerID)
        var results: [ObservedLoadBalancerState] = []
        var networkFailures: [ReconcileStepFailure] = []
        var retainedRows: Set<String> = []

        for ownerID in placements.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let placement = placements[ownerID] else { continue }
            let candidates = (observedByOwner[ownerID] ?? []).sorted {
                $0.rowUUID < $1.rowUUID
            }
            do {
                let retained = try await actuator.ensureLoadBalancer(
                    placement.desired,
                    outsideAddresses: placement.outsideAddresses,
                    networkID: placement.networkID,
                    routerName: placement.routerName,
                    switchNames: placement.switchNames,
                    existing: candidates.first)
                retainedRows.insert(retained)
                for duplicate in candidates where duplicate.rowUUID != retained {
                    try await actuator.removeLoadBalancer(duplicate)
                }
                let backendHealth: [ObservedLoadBalancerBackend]
                var healthError: String?
                do {
                    backendHealth = try await actuator.observeBackendHealth(
                        for: placement.desired)
                } catch {
                    healthError = "Backend health observation failed: \(error.localizedDescription)"
                    backendHealth = placement.desired.backends.values.map {
                        ObservedLoadBalancerBackend(id: validatedProtocolUUID($0.id), healthStatus: .unknown)
                    }
                }
                results.append(
                    ObservedLoadBalancerState(
                        id: ownerID,
                        observedGeneration: placement.desired.generation,
                        status: .active,
                        lastError: healthError,
                        backends: backendHealth))
            } catch {
                logger.error(
                    "Native OVN load-balancer reconciliation failed",
                    metadata: [
                        "loadBalancerId": .string(ownerID.uuidString),
                        "error": .string(error.localizedDescription),
                    ])
                results.append(failure(for: placement.desired, error: error.localizedDescription))
                networkFailures.append(
                    stepFailure(
                        "reconcile load balancer \(ownerID)",
                        error: error,
                        affectedNetworkIDs: [placement.networkID]))
            }
        }

        // Owner-tagged rows omitted from the authoritative desired set are
        // stale. Untagged/operator rows are absent from `observed` by contract.
        let protectedSwitchNames = Set(
            protectedNetworkIDs.map { OVNNaming.switchName(networkId: $0) })
        for stale in observed.sorted(by: { $0.rowUUID < $1.rowUUID })
        where placements[stale.ownerID] == nil && !retainedRows.contains(stale.rowUUID) {
            if stale.networkID.map(protectedNetworkIDs.contains) == true
                || !stale.switchNames.isDisjoint(with: protectedSwitchNames)
            {
                continue
            }
            do {
                try await actuator.removeLoadBalancer(stale)
            } catch {
                logger.error(
                    "Could not remove stale managed OVN load balancer",
                    metadata: [
                        "loadBalancerId": .string(stale.ownerID.uuidString),
                        "error": .string(error.localizedDescription),
                    ])
                let inferredNetworkIDs = Set(
                    networks.compactMap { network in
                        stale.switchNames.contains(
                            OVNNaming.switchName(networkId: validatedProtocolUUID(network.networkID)))
                            ? validatedProtocolUUID(network.networkID) : nil
                    })
                networkFailures.append(
                    stepFailure(
                        "remove stale load balancer \(stale.ownerID)",
                        error: error,
                        affectedNetworkIDs: stale.networkID.map { Set([$0]) }
                            ?? (inferredNetworkIDs.isEmpty ? nil : inferredNetworkIDs)))
            }
        }
        return LoadBalancerReconcileOutcome(
            observations: results,
            networkFailures: networkFailures)
    }

    /// OVN can't translate a floating IP to a load balancer's address: that
    /// address belongs to no port, so the packet has nowhere to go after the
    /// translation. The load balancer has to know the floating IP itself.
    private static func outsideAddresses(
        of loadBalancer: DesiredLoadBalancer, in network: DesiredNetworkState
    ) -> [String] {
        guard network.externalAccess else { return [] }
        return network.floatingIPs.values.filter { $0.logicalIp == loadBalancer.vip }.map(\.externalIp).sorted()
    }

    private static func failure(for desired: DesiredLoadBalancer, error: String)
        -> ObservedLoadBalancerState
    {
        ObservedLoadBalancerState(
            id: validatedProtocolUUID(desired.id),
            observedGeneration: desired.generation,
            status: .error,
            lastError: error,
            backends: desired.backends.values.map {
                ObservedLoadBalancerBackend(id: validatedProtocolUUID($0.id), healthStatus: .error)
            })
    }

    private static func stepFailure(
        _ step: String,
        error: any Error,
        affectedNetworkIDs: Set<UUID>? = nil
    ) -> ReconcileStepFailure {
        ReconcileStepFailure(
            message: "\(step): \(error.localizedDescription)",
            classification: (error as? any ClassifiableError)?.failureClassification ?? .transient,
            affectedNetworkIds: affectedNetworkIDs)
    }
}
