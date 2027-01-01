#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime

private actor HealthReports {
    var changes: [Set<String>] = []

    func record(_ ids: Set<String>) {
        changes.append(ids)
    }
}

extension NetworkServiceLinux {
    fileprivate func installCheckedPlacement(_ desired: DesiredLoadBalancer) -> UInt64 {
        isConnected = true
        let id = validatedProtocolUUID(desired.id)
        checkedLoadBalancers[id] = desired
        lastObservedLoadBalancers = [
            .init(
                id: id, observedGeneration: desired.generation, status: .active,
                backends: LoadBalancerBackendHealthMapper.map(desired: desired, monitors: [], observedAt: Date()))
        ]
        return backendWatchRevision
    }
}

@Suite("Backend health watch")
struct BackendHealthWatchTests {
    @Test("After admission, polls notify on changes and reject expired and superseded reads")
    func pollWithoutWaitingBackends() async throws {
        let service = NetworkServiceLinux(logger: Logger(label: "health-watch"))
        let vm = UUID()
        let desired = DesiredLoadBalancer(
            id: UUID(), name: "web", vip: "10.0.0.250", protocolName: "tcp", generation: 1,
            healthCheck: .init(
                enabled: true, intervalSeconds: 2, timeoutSeconds: 1, successThreshold: 1, failureThreshold: 2),
            listeners: [.init(id: UUID(), port: 80, backendPort: 8080)],
            backends: [
                .init(
                    id: UUID(), ipAddress: "10.0.0.11", vmId: vm, nicIndex: 0, networkId: UUID(),
                    healthCheckSourceIP: "10.0.0.1")
            ])
        let revision = await service.installCheckedPlacement(desired)
        let reports = HealthReports()
        await service.onBackendHealthChange { ids in await reports.record(ids) }
        let online = LoadBalancerServiceMonitorObservation(
            ipAddress: "10.0.0.11", port: 8080, protocolName: "tcp",
            logicalPort: OVNNaming.vmPortName(vmId: vm.uuidString, nicIndex: 0),
            sourceIP: "10.0.0.1", status: "online")
        for _ in 0..<2 {
            try await service.pollBackendHealth(revision) { [online] }
        }
        #expect(await reports.changes == [[desired.id]])
        #expect(await service.observedLoadBalancers()?.first?.backends.values.first?.healthStatus == .online)

        try await service.pollBackendHealth(revision, deadline: .now) { [online] }
        #expect(await reports.changes.count == 2)
        #expect(await service.observedLoadBalancers()?.first?.backends.values.first?.healthStatus == .unknown)
        try await service.pollBackendHealth(revision) { [online] }
        do {
            try await service.pollBackendHealth(revision) { throw CancellationError() }
            Issue.record("Expected the Southbound read to fail")
        } catch is CancellationError {}
        #expect(await reports.changes.count == 4)
        #expect(await service.observedLoadBalancers()?.first?.backends.values.first?.healthStatus == .unknown)
        try await service.pollBackendHealth(revision) {
            await service.invalidateBackendWatch()
            return [online]
        }
        #expect(await reports.changes.count == 4)
        #expect(await service.observedLoadBalancers()?.first?.backends.values.first?.healthStatus == .unknown)
    }
}
#endif
