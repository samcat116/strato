#if os(Linux)
import Foundation
import NIOPosix
import StratoAgentCore
import StratoShared
import SwiftOVN
import Testing

@testable import StratoAgentRuntime

/// Load balancers against a real `ovsdb-server`. Skipped without the packages
/// that `OVNTopologyHandoverFenceTests` needs.
@Suite(
    "OVN load balancers", .serialized, .timeLimit(.minutes(2)),
    .enabled(if: RealNorthbound.isAvailable, "ovsdb-server and the OVN NB schema are not installed"))
final class OVNLoadBalancerTests {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    deinit {
        // Never `syncShutdownGracefully()` from a test's deinit.
        group.shutdownGracefully { _ in }
    }

    private let network = UUID()
    private let desired = DesiredLoadBalancer(
        id: UUID(), name: "web", vip: "10.0.0.250", protocolName: "tcp", generation: 1,
        healthCheck: .init(
            enabled: true, intervalSeconds: 5, timeoutSeconds: 2, successThreshold: 2, failureThreshold: 3),
        listeners: [
            .init(id: UUID(), port: 80, backendPort: 8080), .init(id: UUID(), port: 443, backendPort: 8443),
        ],
        backends: [
            .init(
                id: UUID(), ipAddress: "10.0.0.11", vmId: UUID(), nicIndex: 0, networkId: UUID(),
                healthCheckSourceIP: "10.0.0.1")
        ])

    private func ensure(
        _ outsideAddresses: [String] = [], _ changed: DesiredLoadBalancer? = nil, on agent: NetworkServiceLinux
    ) async throws {
        _ = try await agent.ensureLoadBalancer(
            changed ?? desired, outsideAddresses: outsideAddresses, networkID: network, routerName: "lr-a",
            switchNames: ["net"],
            existing: try await agent.observeManagedLoadBalancers().first)
    }

    /// What OVN writes once it has checked these backends.
    private func results(_ backends: [DesiredLoadBalancerBackend]) -> [LoadBalancerServiceMonitorObservation] {
        backends.flatMap { backend in
            [8080, 8443].map {
                .init(
                    ipAddress: backend.ipAddress, port: $0, protocolName: "tcp",
                    logicalPort: OVNNaming.vmPortName(vmId: backend.vmID, nicIndex: 0),
                    sourceIP: backend.healthCheckSourceIp, status: "online")
            }
        }
    }

    private func withNetwork(_ body: (NetworkServiceLinux, OVNManager) async throws -> Void) async throws {
        try await RealNorthbound.withServer(on: group) { northbound in
            let manager = try await northbound.manager()
            _ = try await manager.createLogicalRouter(OVNLogicalRouter(name: "lr-a"))
            _ = try await manager.createLogicalSwitch(OVNLogicalSwitch(name: "net"))
            try await body(try await northbound.agent(), manager)
        }
    }

    @Test("A new backend is checked on a spare port and joins the listeners after its first result")
    func newBackendWaitsForItsCheck() async throws {
        try await withNetwork { agent, manager in
            try await ensure(on: agent)
            var row = try #require(await manager.getLoadBalancers().first)
            #expect(
                row.vips == [
                    "10.0.0.250:80": "", "10.0.0.250:443": "",
                    "10.0.0.250:65535": "10.0.0.11:8080", "10.0.0.250:65534": "10.0.0.11:8443",
                ])
            var checks = try await manager.getLoadBalancerHealthChecks()
            #expect(Set(checks.map(\.vip)) == Set(row.vips.keys))
            #expect(Set(row.health_check ?? []) == Set(checks.compactMap(\.uuid)))
            #expect(row.ip_port_mappings?.keys.sorted() == ["10.0.0.11"])

            try await agent.admitBackends(checkedBy: [])
            #expect(await !agent.loadBalancersWithWaitingBackends.isEmpty)
            #expect(try await manager.getLoadBalancers().first?.vips == row.vips)
            try await agent.admitBackends(checkedBy: results(desired.backends.values))
            #expect(await agent.loadBalancersWithWaitingBackends.isEmpty)
            let served = ["10.0.0.250:80": "10.0.0.11:8080", "10.0.0.250:443": "10.0.0.11:8443"]
            row = try #require(await manager.getLoadBalancers().first)
            #expect(row.vips == served)
            #expect(row.external_ids?[NetworkServiceLinux.waitingBackendsKey] == nil)
            checks = try await manager.getLoadBalancerHealthChecks()
            #expect(Set(checks.map(\.vip)) == Set(served.keys))

            // A second one. The first goes on serving, also through the next pass.
            var grown = desired
            let second = DesiredLoadBalancerBackend(
                id: UUID(), ipAddress: "10.0.0.12", vmId: UUID(), nicIndex: 0, networkId: UUID(),
                healthCheckSourceIP: "10.0.0.1")
            grown.backends.values.append(second)
            for _ in 1...2 {
                try await ensure([], grown, on: agent)
                row = try #require(await manager.getLoadBalancers().first)
                #expect(
                    row.vips
                        == served.merging([
                            "10.0.0.250:65535": "10.0.0.12:8080", "10.0.0.250:65534": "10.0.0.12:8443",
                        ]) { $1 })
                #expect(row.external_ids?[NetworkServiceLinux.waitingBackendsKey] == "10.0.0.12")
            }
            try await agent.admitBackends(checkedBy: results([second]))
            #expect(await agent.loadBalancersWithWaitingBackends.isEmpty)
            row = try #require(await manager.getLoadBalancers().first)
            #expect(
                row.vips == [
                    "10.0.0.250:80": "10.0.0.11:8080,10.0.0.12:8080",
                    "10.0.0.250:443": "10.0.0.11:8443,10.0.0.12:8443",
                ])
        }
    }

    @Test("Removing a load balancer leaves nothing on its switch and router")
    func removes() async throws {
        try await withNetwork { agent, manager in
            try await ensure(on: agent)
            let observed = try #require(await agent.observeManagedLoadBalancers().first)
            #expect(observed.switchNames == ["net"])
            #expect(observed.routerNames == ["lr-a"])
            try await agent.removeLoadBalancer(observed)
            #expect(try await manager.getLoadBalancers().isEmpty)
            #expect(try await manager.getLoadBalancerHealthChecks().isEmpty)
            #expect(try await manager.getLogicalSwitch(named: "net")?.loadBalancer?.isEmpty != false)
            #expect(try await manager.getLogicalRouter(named: "lr-a")?.load_balancer?.isEmpty != false)
        }
    }

    @Test("Without health checks a backend serves at once, and turning them on or off keeps it serving")
    func togglesHealthChecks() async throws {
        try await withNetwork { agent, manager in
            let served = ["10.0.0.250:80": "10.0.0.11:8080", "10.0.0.250:443": "10.0.0.11:8443"]
            var unchecked = desired
            unchecked.healthCheck.enabled = false
            for (wanted, checks) in [(unchecked, 0), (desired, 2), (unchecked, 0)] {
                try await ensure([], wanted, on: agent)
                let row = try #require(await manager.getLoadBalancers().first)
                #expect(row.vips == served)
                #expect(row.health_check?.count ?? 0 == checks)
                #expect(try await manager.getLoadBalancerHealthChecks().count == checks)
                #expect((row.ip_port_mappings ?? [:]).count == (checks == 0 ? 0 : 1))
            }
        }
    }

    @Test("A floating IP is served and health checked like the load balancer's own address")
    func servesOutsideAddresses() async throws {
        try await withNetwork { agent, manager in
            let inside = ["10.0.0.250:80": "10.0.0.11:8080", "10.0.0.250:443": "10.0.0.11:8443"]

            try await ensure([], on: agent)
            try await agent.admitBackends(checkedBy: results(desired.backends.values))
            var row = try #require(await manager.getLoadBalancers().first)
            #expect(row.vips == inside)
            #expect(row.options ?? [:] == [:])
            let insideChecks = Set(try await manager.getLoadBalancerHealthChecks().compactMap(\.uuid))
            #expect(insideChecks.count == 2)

            try await ensure(["203.0.113.50"], on: agent)
            row = try #require(await manager.getLoadBalancers().first)
            #expect(
                row.vips
                    == inside.merging(["203.0.113.50:80": "10.0.0.11:8080", "203.0.113.50:443": "10.0.0.11:8443"]) {
                        $1
                    })
            #expect(row.options == ["neighbor_responder": "all"])
            let checks = try await manager.getLoadBalancerHealthChecks()
            #expect(Set(checks.map(\.vip)) == Set((row.vips ?? [:]).keys))
            #expect(insideChecks.isSubset(of: Set(checks.compactMap(\.uuid))))
            #expect(Set(row.health_check ?? []) == Set(checks.compactMap(\.uuid)))

            // Nothing to change on the next pass.
            try await ensure(["203.0.113.50"], on: agent)
            #expect(Set(try await manager.getLoadBalancerHealthChecks().map(\.uuid)) == Set(checks.map(\.uuid)))

            try await ensure([], on: agent)
            row = try #require(await manager.getLoadBalancers().first)
            #expect(row.vips == inside)
            #expect(row.options ?? [:] == [:])
            #expect(Set(try await manager.getLoadBalancerHealthChecks().compactMap(\.uuid)) == insideChecks)
        }
    }
}
#endif
