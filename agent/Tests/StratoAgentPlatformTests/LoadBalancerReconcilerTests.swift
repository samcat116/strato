import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Load Balancer Reconciler")
struct LoadBalancerReconcilerTests {
    private let vipNetworkID = UUID(uuidString: "00000000-0000-0000-0000-000000000101")!
    private let backendNetworkID = UUID(uuidString: "00000000-0000-0000-0000-000000000102")!
    private let loadBalancerID = UUID(uuidString: "00000000-0000-0000-0000-000000000201")!
    private let backendID = UUID(uuidString: "00000000-0000-0000-0000-000000000301")!
    private let vmID = UUID(uuidString: "00000000-0000-0000-0000-000000000401")!

    private func desired(
        healthCheckEnabled: Bool = true,
        listeners: [DesiredLoadBalancerListener]? = nil,
        backends: [DesiredLoadBalancerBackend]? = nil
    ) -> DesiredLoadBalancer {
        DesiredLoadBalancer(
            id: loadBalancerID,
            name: "api",
            vip: "10.0.0.10",
            protocolName: "tcp",
            generation: 7,
            healthCheck: DesiredLoadBalancerHealthCheck(
                enabled: healthCheckEnabled,
                intervalSeconds: 5,
                timeoutSeconds: 2,
                successThreshold: 2,
                failureThreshold: 3),
            listeners: listeners ?? [
                DesiredLoadBalancerListener(id: UUID(), port: 443, backendPort: 6443)
            ],
            backends: backends ?? [
                DesiredLoadBalancerBackend(
                    id: backendID,
                    ipAddress: "10.1.0.20",
                    vmId: vmID,
                    nicIndex: 1,
                    networkId: backendNetworkID,
                    healthCheckSourceIP: "10.1.0.1")
            ])
    }

    private func network(
        loadBalancers: [DesiredLoadBalancer], externalAccess: Bool = true, floatingIPs: [DesiredFloatingIP] = []
    ) -> DesiredNetworkState {
        DesiredNetworkState(
            networkId: vipNetworkID,
            name: "frontend",
            subnet: "10.0.0.0/24",
            gateway: "10.0.0.1",
            routerKey: "project-1",
            externalAccess: externalAccess,
            generation: 1,
            floatingIPs: floatingIPs,
            loadBalancers: loadBalancers)
    }

    @Test("Only changed health wakes a report, including monitor loss, disconnect and recovery")
    func refreshWithoutDesiredStateChanges() {
        let lb = desired()
        let watched = [loadBalancerID: lb]
        var states = [
            ObservedLoadBalancerState(
                id: loadBalancerID, observedGeneration: 7, status: .active,
                backends: [.init(id: backendID, healthStatus: .unknown)]),
            ObservedLoadBalancerState(id: UUID(), observedGeneration: 7, status: .active),
        ]
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        func tick(_ status: String?) -> Set<String> {
            now.addTimeInterval(2)
            let monitors = status.map {
                [
                    LoadBalancerServiceMonitorObservation(
                        ipAddress: "10.1.0.20", port: 6443, protocolName: "tcp",
                        logicalPort: OVNNaming.vmPortName(vmId: vmID.uuidString, nicIndex: 1),
                        sourceIP: "10.1.0.1", status: $0)
                ]
            }
            return LoadBalancerBackendHealthMapper.refresh(
                &states, watching: watched, monitors: monitors, observedAt: now)
        }

        #expect(LoadBalancerBackendHealthMapper.needsWatch(lb))
        #expect(!LoadBalancerBackendHealthMapper.needsWatch(desired(healthCheckEnabled: false)))
        #expect(!LoadBalancerBackendHealthMapper.needsWatch(desired(listeners: [])))
        #expect(!LoadBalancerBackendHealthMapper.needsWatch(desired(backends: [])))
        #expect(tick("online") == [lb.id])
        #expect(tick("online").isEmpty)
        #expect(states[0].backends.values[0].lastCheckedAt.date == now)
        #expect(tick("offline") == [lb.id])
        #expect(states[0].backends.values[0].healthStatus == .offline)
        #expect(tick("error") == [lb.id])
        #expect(states[0].backends.values[0].healthStatus == .error)
        #expect(tick("online") == [lb.id])
        #expect(tick(nil) == [lb.id])
        #expect(states[0].backends.values[0].healthStatus == .unknown)
        #expect(!states[0].backends.values[0].hasLastCheckedAt)
        #expect(tick(nil).isEmpty)
        #expect(tick("online") == [lb.id])
        #expect(states[0].backends.values[0].healthStatus == .online)
        #expect(states[0].observedGeneration == 7)
        #expect(states[1].backends.values.isEmpty)
    }

    @Test("A late poll cannot change deleted, replaced, failed or superseded placements")
    func staleHealthPoll() {
        let lb = desired()
        let online = ObservedLoadBalancerBackend(id: backendID, healthStatus: .online)
        let active = ObservedLoadBalancerState(
            id: loadBalancerID, observedGeneration: 7, status: .active, backends: [online])
        var replacement = active
        replacement.backends.values[0].id = UUID().uuidString
        var newer = active
        newer.observedGeneration += 1
        var failed = active
        failed.status = .error
        for original in [[], [replacement], [newer], [failed]] {
            var states = original
            let changed = LoadBalancerBackendHealthMapper.refresh(
                &states, watching: [loadBalancerID: lb], monitors: [], observedAt: Date())
            #expect(changed.isEmpty)
            #expect(states == original)
        }
        var states = [active]
        let changed = LoadBalancerBackendHealthMapper.refresh(
            &states, watching: [loadBalancerID: lb], monitors: [], observedAt: Date())
        #expect(changed == [lb.id])
        #expect(states[0].backends.values[0].healthStatus == .unknown)
    }

    @Test("Southbound service monitors report online and offline backend health")
    func mapsServiceMonitorHealth() throws {
        let firstBackendID = UUID()
        let secondBackendID = UUID()
        let listenerA = DesiredLoadBalancerListener(id: UUID(), port: 80, backendPort: 8080)
        let listenerB = DesiredLoadBalancerListener(id: UUID(), port: 443, backendPort: 8443)
        let loadBalancer = desired(
            listeners: [listenerA, listenerB],
            backends: [
                DesiredLoadBalancerBackend(
                    id: firstBackendID,
                    ipAddress: "10.1.0.20",
                    vmId: vmID,
                    nicIndex: 1,
                    networkId: backendNetworkID,
                    healthCheckSourceIP: "10.1.0.1"),
                DesiredLoadBalancerBackend(
                    id: secondBackendID,
                    ipAddress: "192.0.2.40"),
            ])
        let logicalPort = OVNNaming.vmPortName(vmId: vmID.uuidString, nicIndex: 1)
        let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let result = LoadBalancerBackendHealthMapper.map(
            desired: loadBalancer,
            monitors: [
                LoadBalancerServiceMonitorObservation(
                    monitorType: "load-balancer",
                    ipAddress: "10.1.0.20",
                    port: 8080,
                    protocolName: "tcp",
                    logicalPort: logicalPort,
                    sourceIP: "10.1.0.1",
                    status: "online"),
                LoadBalancerServiceMonitorObservation(
                    monitorType: "load-balancer",
                    ipAddress: "10.1.0.20",
                    port: 8443,
                    protocolName: "tcp",
                    logicalPort: logicalPort,
                    sourceIP: "10.1.0.1",
                    status: "online"),
                LoadBalancerServiceMonitorObservation(
                    monitorType: "load-balancer",
                    ipAddress: "192.0.2.40",
                    port: 8080,
                    protocolName: "tcp",
                    status: "offline"),
                // A monitor for another protocol must not make this backend
                // look healthy.
                LoadBalancerServiceMonitorObservation(
                    monitorType: "load-balancer",
                    ipAddress: "192.0.2.40",
                    port: 8443,
                    protocolName: "udp",
                    status: "online"),
            ],
            observedAt: checkedAt)

        #expect(result.count == 2)
        #expect(result[0].id == firstBackendID.uuidString)
        #expect(result[0].healthStatus == .online)
        #expect(result[0].lastCheckedAt.date == checkedAt)
        #expect(result[1].id == secondBackendID.uuidString)
        #expect(result[1].healthStatus == .offline)
        #expect(result[1].lastCheckedAt.date == checkedAt)
    }

    @Test("A missing service monitor remains unknown without a fabricated timestamp")
    func missingServiceMonitorIsUnknown() throws {
        let result = LoadBalancerBackendHealthMapper.map(
            desired: desired(),
            monitors: [],
            observedAt: Date())

        let backend = try #require(result.first)
        #expect(backend.healthStatus == .unknown)
        #expect(!backend.hasLastCheckedAt)
    }

    @Test("A backend stays unknown until every listener monitor has reported")
    func partialServiceMonitorIsUnknown() throws {
        let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let result = LoadBalancerBackendHealthMapper.map(
            desired: desired(
                listeners: [
                    DesiredLoadBalancerListener(id: UUID(), port: 80, backendPort: 8080),
                    DesiredLoadBalancerListener(id: UUID(), port: 443, backendPort: 8443),
                ]),
            monitors: [
                LoadBalancerServiceMonitorObservation(
                    monitorType: "load-balancer",
                    ipAddress: "10.1.0.20",
                    port: 8080,
                    protocolName: "tcp",
                    logicalPort: OVNNaming.vmPortName(
                        vmId: vmID.uuidString, nicIndex: 1),
                    sourceIP: "10.1.0.1",
                    status: "online")
            ],
            observedAt: checkedAt)

        let backend = try #require(result.first)
        #expect(backend.healthStatus == .unknown)
        #expect(backend.lastCheckedAt.date == checkedAt)
    }

    @Test("Reconciliation is idempotent, preserves observed health, and removes stale rows")
    func reconcilesAuthoritatively() async throws {
        let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let actuator = FakeLoadBalancerActuator(
            backendHealth: [
                ObservedLoadBalancerBackend(
                    id: backendID,
                    healthStatus: .offline,
                    lastCheckedAt: checkedAt)
            ])
        let logger = Logger(label: "LoadBalancerReconcilerTests")
        let wanted = desired()

        let first = try #require(
            await LoadBalancerReconciler.reconcileWithOutcome(
                networks: [network(loadBalancers: [wanted])],
                actuator: actuator,
                logger: logger
            ).observations)
        let second = try #require(
            await LoadBalancerReconciler.reconcileWithOutcome(
                networks: [network(loadBalancers: [wanted])],
                actuator: actuator,
                logger: logger
            ).observations)

        #expect(first == second)
        #expect(first.first?.status == .active)
        #expect(first.first?.backends.values.first?.healthStatus == .offline)
        #expect(first.first?.backends.values.first?.lastCheckedAt.date == checkedAt)
        #expect(await actuator.createCount() == 1)
        #expect(await actuator.rowCount() == 1)
        #expect(
            await actuator.attachedSwitches()
                == [
                    OVNNaming.switchName(networkId: vipNetworkID),
                    OVNNaming.switchName(networkId: backendNetworkID),
                ])
        #expect(await actuator.attachedRouters() == ["lr-project-1"])

        let deleted = try #require(
            await LoadBalancerReconciler.reconcileWithOutcome(
                networks: [network(loadBalancers: [])],
                actuator: actuator,
                logger: logger
            ).observations)
        #expect(deleted.isEmpty)
        #expect(await actuator.rowCount() == 0)
        #expect(await actuator.removedCount() == 1)
    }

    @Test("A failed stale-row teardown is attributed to its owning network")
    func attributesStaleTeardownFailure() async throws {
        let actuator = FakeLoadBalancerActuator(
            backendHealth: [], failingRemovalRows: ["stale-row"])
        await actuator.seed(
            ManagedLoadBalancerObservation(
                rowUUID: "stale-row",
                ownerID: loadBalancerID,
                networkID: vipNetworkID,
                switchNames: [OVNNaming.switchName(networkId: vipNetworkID)]))

        let outcome = await LoadBalancerReconciler.reconcileWithOutcome(
            networks: [network(loadBalancers: [])],
            actuator: actuator,
            logger: Logger(label: "LoadBalancerReconcilerTests"))

        #expect(outcome.observations?.isEmpty == true)
        #expect(outcome.networkFailures.count == 1)
        #expect(outcome.networkFailures[0].affectedNetworkIds == [vipNetworkID])
        #expect(await actuator.rowCount() == 1)
    }

    @Test("Floating IPs that lead to a load balancer become addresses of it")
    func passesOutsideAddresses() async throws {
        let floatingIPs = [
            DesiredFloatingIP(externalIP: "203.0.113.51", logicalIP: "10.0.0.10"),
            DesiredFloatingIP(externalIP: "203.0.113.50", logicalIP: "10.0.0.10"),
            DesiredFloatingIP(externalIP: "203.0.113.9", logicalIP: "10.0.0.9", vmId: vmID, nicIndex: 0),
        ]
        for (externalAccess, expected) in [(true, ["203.0.113.50", "203.0.113.51"]), (false, [])] {
            let actuator = FakeLoadBalancerActuator(backendHealth: [])
            _ = await LoadBalancerReconciler.reconcileWithOutcome(
                networks: [
                    network(loadBalancers: [desired()], externalAccess: externalAccess, floatingIPs: floatingIPs)
                ],
                actuator: actuator, logger: Logger(label: "LoadBalancerReconcilerTests"))
            #expect(await actuator.outsideAddresses == expected)
        }
    }

    @Test("A stale network payload protects all load balancers owned by that network")
    func protectsLoadBalancersForStaleNetwork() async throws {
        let actuator = FakeLoadBalancerActuator(backendHealth: [])
        await actuator.seed(
            ManagedLoadBalancerObservation(
                rowUUID: "newer-row",
                ownerID: loadBalancerID,
                networkID: vipNetworkID,
                switchNames: [OVNNaming.switchName(networkId: vipNetworkID)]))

        let outcome = await LoadBalancerReconciler.reconcileWithOutcome(
            networks: [],
            actuator: actuator,
            logger: Logger(label: "LoadBalancerReconcilerTests"),
            protectedNetworkIDs: [vipNetworkID])

        #expect(outcome.observations?.isEmpty == true)
        #expect(outcome.networkFailures.isEmpty)
        #expect(await actuator.rowCount() == 1)
        #expect(await actuator.removedCount() == 0)
    }

}

private actor FakeLoadBalancerActuator: LoadBalancerActuator {
    private var rows: [String: ManagedLoadBalancerObservation] = [:]
    private var creations = 0
    private var removals = 0
    private(set) var outsideAddresses: [String]?
    private let backendHealth: [ObservedLoadBalancerBackend]
    private let failingRemovalRows: Set<String>

    init(
        backendHealth: [ObservedLoadBalancerBackend],
        failingRemovalRows: Set<String> = []
    ) {
        self.backendHealth = backendHealth
        self.failingRemovalRows = failingRemovalRows
    }

    func seed(_ observation: ManagedLoadBalancerObservation) {
        rows[observation.rowUUID] = observation
    }

    func observeManagedLoadBalancers() -> [ManagedLoadBalancerObservation] {
        Array(rows.values)
    }

    func ensureLoadBalancer(
        _ desired: DesiredLoadBalancer,
        outsideAddresses: [String],
        networkID: UUID,
        routerName: String,
        switchNames: Set<String>,
        existing: ManagedLoadBalancerObservation?
    ) -> String {
        self.outsideAddresses = outsideAddresses
        let rowUUID: String
        if let existing {
            rowUUID = existing.rowUUID
        } else {
            creations += 1
            rowUUID = "row-\(creations)"
        }
        rows[rowUUID] = ManagedLoadBalancerObservation(
            rowUUID: rowUUID,
            ownerID: validatedProtocolUUID(desired.id),
            networkID: networkID,
            switchNames: switchNames,
            routerNames: [routerName])
        return rowUUID
    }

    func observeBackendHealth(
        for desired: DesiredLoadBalancer
    ) -> [ObservedLoadBalancerBackend] {
        backendHealth
    }

    struct RemovalFailure: Error {}

    func removeLoadBalancer(_ observed: ManagedLoadBalancerObservation) throws {
        guard !failingRemovalRows.contains(observed.rowUUID) else {
            throw RemovalFailure()
        }
        rows[observed.rowUUID] = nil
        removals += 1
    }

    func createCount() -> Int { creations }
    func rowCount() -> Int { rows.count }
    func removedCount() -> Int { removals }
    func attachedSwitches() -> Set<String> {
        rows.values.first?.switchNames ?? []
    }
    func attachedRouters() -> Set<String> {
        rows.values.first?.routerNames ?? []
    }
}
