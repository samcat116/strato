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
    .serialized, .timeLimit(.minutes(2))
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

    /// What the agent needs from CoreDNS so that no ordinary change restarts it.
    /// Run this against a new CoreDNS before changing the version that
    /// install.sh pins.
    @Test("Record and network changes are served without a restart, whichever way the serial moves")
    func reload() async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["STRATO_TEST_COREDNS_BINARY"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("resolver-reload-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let logger = Logger(label: "resolver-reload")
        let host = ResolverProcessHost(binaryPath: binary, ipBinaryPath: "/usr/sbin/ip", logger: logger)
        let path = root.appendingPathComponent("dns").path
        let supervisor = ResolverSupervisor(root: path, host: host, logger: logger)
        // Serials come from the contents, so they go down as often as up.
        // Going from one value to the other and back covers both.
        let (first, second) = (UUID(), UUID())
        func request(_ values: [(network: UUID, address: String, value: String)]) -> ResolverRenderRequest {
            ResolverRenderRequest(
                networks: values.map { Self.network(id: $0.network, address: $0.address, value: $0.value) })
        }

        do {
            await supervisor.reconcile(request([(first, "127.199.0.1", "one")]))
            try await waitForAnswer("one", from: "127.199.0.1")
            let pid = try #require(host.adoptable(root: path)?.pid)
            for value in ["two", "one"] {
                await supervisor.reconcile(request([(first, "127.199.0.1", value)]))
                try await waitForAnswer(value, from: "127.199.0.1", seconds: 20)
            }

            // Another network with the same zone name and other contents.
            await supervisor.reconcile(
                request([(first, "127.199.0.1", "one"), (second, "127.199.0.2", "other")]))
            try await waitForAnswer("other", from: "127.199.0.2", seconds: 20)
            #expect(try await answers("one", from: "127.199.0.1"))
            #expect(host.adoptable(root: path)?.pid == pid, "a change must not restart the host's only resolver")
        } catch {
            await supervisor.shutdown()
            throw error
        }
        await supervisor.shutdown()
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
        ResolverRenderRequest(networks: [network(id: id, address: "127.199.0.1", value: "handoff")])
    }

    private static func network(id: UUID, address: String, value: String) -> CoreDNSZoneRenderer.Network {
        CoreDNSZoneRenderer.Network(
            networkId: id, bindAddresses: [address],
            zones: [
                DesiredDNSZone(
                    zoneId: UUID(), zoneName: "handoff.test", networkIds: [id],
                    records: [DesiredDNSRecord(name: "hello.handoff.test", type: "TXT", values: [value])],
                    recordsHash: value)
            ], upstreams: [], searchDomain: nil)
    }

    private func waitForAnswer(
        _ value: String = "handoff", from address: String = "127.199.0.1", seconds: Int = 1
    ) async throws {
        var serving = false
        for _ in 0..<(seconds * 10) {
            if try await answers(value, from: address) {
                serving = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(serving, "real resolver must answer the TXT zone with \(value) before proceeding")
    }

    private func answers(_ value: String = "handoff", from address: String = "127.199.0.1") async throws -> Bool {
        let result = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/dig"),
            arguments: ["@\(address)", "hello.handoff.test", "TXT", "+short", "+time=1", "+tries=1"],
            timeout: .seconds(3))
        return result.terminationStatus == 0 && result.combinedOutput.contains("\"\(value)\"")
    }
}

extension Agent {
    fileprivate func installResolverForLifecycleTest(_ supervisor: ResolverSupervisor, update: Bool) {
        resolverSupervisor = supervisor
        updateRestartPending = update
    }
}
#endif
