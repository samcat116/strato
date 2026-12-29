#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime

/// Opt-in: run only in an isolated Linux container/network namespace with
/// CoreDNS and dig installed. It binds a real UDP/TCP port 53 on loopback.
@Suite(
    "Resolver update process lifecycle",
    .enabled(if: ProcessInfo.processInfo.environment["STRATO_TEST_COREDNS_BINARY"] != nil),
    .serialized, .timeLimit(.minutes(1))
)
struct ResolverUpdateLifecycleTests {
    @Test("Agent stop preserves DNS only for a verified update", arguments: [true, false])
    func shutdown(preserving: Bool) async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["STRATO_TEST_COREDNS_BINARY"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("resolver-life-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let logger = Logger(label: "resolver-lifecycle")
        let host = ResolverProcessHost(binaryPath: binary, ipBinaryPath: "/usr/sbin/ip", logger: logger)
        let path = root.appendingPathComponent("dns").path
        let supervisor = ResolverSupervisor(root: path, host: host, logger: logger)
        let successor = ResolverSupervisor(root: path, host: host, logger: logger)
        let id = UUID()
        let request = ResolverRenderRequest(networks: [
            CoreDNSZoneRenderer.Network(
                networkId: id, bindAddresses: ["127.199.0.1"],
                zones: [
                    DesiredDNSZone(
                        zoneId: UUID(), zoneName: "handoff.test", networkIds: [id],
                        records: [DesiredDNSRecord(name: "hello.handoff.test", type: "TXT", values: ["handoff"])],
                        recordsHash: "first")
                ], upstreams: [], searchDomain: nil)
        ])
        let agent = Agent(
            agentID: "resolver-test", webSocketURL: "ws://127.0.0.1:1/agent/ws",
            configuration: runtimeTestConfiguration(path: root.path, simulation: SimulationConfig(enabled: true)),
            logger: logger)

        do {
            await supervisor.reconcile(request)
            await agent.installResolverForLifecycleTest(supervisor, update: preserving)
            var serving = false
            for _ in 0..<10 {
                if try await answers() {
                    serving = true
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            try #require(serving, "real resolver must answer the TXT zone before shutdown")
            let pid = try #require(host.adoptable(root: path)?.pid)
            #expect(!host.isAlive(pid: pid, root: root.path), "another directory must not own the process")

            await agent.stop()
            if preserving {
                #expect(host.adoptable(root: path)?.pid == pid)
                #expect(try await answers(), "DNS must work during the handoff before any successor reconcile")
                await successor.reconcile(request)
                #expect(host.adoptable(root: path)?.pid == pid)
                #expect(try await answers(), "successor must adopt rather than restart")
                let network = NetworkServiceLinux(resolverSupervisor: successor, logger: logger)
                _ = await network.reconcileNetworks(
                    [], authoritative: false, networkController: nil, securityGroups: nil,
                    portMemberships: [], metadataNetworks: nil, resolverNetworks: [],
                    dnsZones: nil, siteUplink: nil)
            }
            // Ordinary stop and explicit drained desired state leave no answer.
            #expect(host.adoptable(root: path) == nil)
            #expect(!(try await answers()))
        } catch {
            await supervisor.shutdown()
            await successor.shutdown()
            throw error
        }
        await successor.shutdown()
    }

    private func answers() async throws -> Bool {
        let result = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/dig"),
            arguments: ["@127.199.0.1", "hello.handoff.test", "TXT", "+short", "+time=1", "+tries=1"],
            timeout: .seconds(3))
        return result.terminationStatus == 0 && result.combinedOutput.contains("\"handoff\"")
    }
}

extension Agent {
    fileprivate func installResolverForLifecycleTest(_ supervisor: ResolverSupervisor, update: Bool) {
        resolverSupervisor = supervisor
        updateRestartPending = update
    }
}
#endif
