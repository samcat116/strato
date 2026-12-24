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

    private func ensure(_ outsideAddresses: [String], on agent: NetworkServiceLinux) async throws {
        _ = try await agent.ensureLoadBalancer(
            desired, outsideAddresses: outsideAddresses, networkID: network, routerName: "lr-a", switchNames: ["net"],
            existing: try await agent.observeManagedLoadBalancers().first)
    }

    @Test("A floating IP is served and health checked like the load balancer's own address")
    func servesOutsideAddresses() async throws {
        let northbound = try RealNorthbound(group: group)
        do {
            try northbound.start()
            let agent = try await northbound.agent()
            let manager = try await northbound.manager()
            _ = try await manager.createLogicalRouter(OVNLogicalRouter(name: "lr-a"))
            _ = try await manager.createLogicalSwitch(OVNLogicalSwitch(name: "net"))
            let inside = ["10.0.0.250:80": "10.0.0.11:8080", "10.0.0.250:443": "10.0.0.11:8443"]

            try await ensure([], on: agent)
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
        } catch {
            await northbound.shutDown()
            throw error
        }
        await northbound.shutDown()
    }
}
#endif
