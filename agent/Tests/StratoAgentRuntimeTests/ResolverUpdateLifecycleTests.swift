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
    "Resolver process recovery and shutdown",
    .enabled(if: ProcessInfo.processInfo.environment["STRATO_TEST_COREDNS_BINARY"] != nil),
    .serialized, .timeLimit(.minutes(1))
)
struct ResolverUpdateLifecycleTests {
    @Test("Agent stop drains DNS even if an update replacement never starts", arguments: [true, false])
    func shutdown(update: Bool) async throws {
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
        let request = Self.request(id: id)
        let agent = Agent(
            agentID: "resolver-test", webSocketURL: "ws://127.0.0.1:1/agent/ws",
            configuration: runtimeTestConfiguration(path: root.path, simulation: SimulationConfig(enabled: true)),
            logger: logger)

        do {
            await supervisor.reconcile(request)
            await agent.installResolverForLifecycleTest(supervisor, update: update)
            try await waitForAnswer()
            let pid = try #require(host.adoptable(root: path)?.pid)
            #expect(!host.isAlive(pid: pid, root: root.path), "another directory must not own the process")

            await agent.stop()
            #expect(host.adoptable(root: path) == nil)
            #expect(!(try await answers()), "no replacement is needed to stop serving stale DNS")
            await supervisor.reconcile(request)
            #expect(host.adoptable(root: path) == nil, "late work must not revive the departing supervisor")

            // A replacement that cannot yet obtain desired state must not
            // serve the old zone. Once it does reconcile, DNS can recover.
            await successor.reconcile(nil)
            #expect(!(try await answers()))
            await successor.reconcile(request)
            try await waitForAnswer()
            #expect(host.adoptable(root: path)?.pid != pid)
            let network = NetworkServiceLinux(resolverSupervisor: successor, logger: logger)
            _ = await network.reconcileNetworks(
                [], authoritative: false, networkController: nil, securityGroups: nil,
                portMemberships: [], metadataNetworks: nil, resolverNetworks: [],
                dnsZones: nil, siteUplink: nil)
            #expect(host.adoptable(root: path) == nil)
            #expect(!(try await answers()))
        } catch {
            await supervisor.shutdown()
            await successor.shutdown()
            throw error
        }
        await successor.shutdown()
    }

    @Test("A recorded orphan can be re-adopted or stopped before any desired-state sync", arguments: [true, false])
    func recoverOrphan(reconcileFirst: Bool) async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["STRATO_TEST_COREDNS_BINARY"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("resolver-orphan-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let logger = Logger(label: "resolver-recovery")
        let host = ResolverProcessHost(binaryPath: binary, ipBinaryPath: "/usr/sbin/ip", logger: logger)
        let path = root.appendingPathComponent("dns").path
        let request = Self.request(id: UUID())
        try host.writeConfiguration(request.render(), root: path)
        // This process stands in for an orphan left by abrupt agent exit. No
        // supervisor owns its handle; the successor only knows its PID record.
        let handle = try host.spawn(root: path) {}
        let successor = ResolverSupervisor(root: path, host: host, logger: logger)
        do {
            try await waitForAnswer()
            let pid = try #require(host.adoptable(root: path)?.pid)
            if reconcileFirst {
                await successor.reconcile(request)
                #expect(host.adoptable(root: path)?.pid == pid)
                #expect(try await answers())
            }
            await successor.shutdown()
            #expect(host.adoptable(root: path) == nil)
            #expect(!(try await answers()))
        } catch {
            await successor.shutdown()
            await handle.terminate()
            throw error
        }
        await handle.terminate()
    }

    private static func request(id: UUID) -> ResolverRenderRequest {
        ResolverRenderRequest(networks: [
            CoreDNSZoneRenderer.Network(
                networkId: id, bindAddresses: ["127.199.0.1"],
                zones: [
                    DesiredDNSZone(
                        zoneId: UUID(), zoneName: "handoff.test", networkIds: [id],
                        records: [DesiredDNSRecord(name: "hello.handoff.test", type: "TXT", values: ["handoff"])],
                        recordsHash: "first")
                ], upstreams: [], searchDomain: nil)
        ])
    }

    private func waitForAnswer() async throws {
        var serving = false
        for _ in 0..<10 {
            if try await answers() {
                serving = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(serving, "real resolver must answer the TXT zone before proceeding")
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
