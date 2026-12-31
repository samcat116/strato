#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime

/// Opt-in: run only in an isolated Linux container/network namespace with
/// CoreDNS and dig installed. It binds a real UDP/TCP port 53 on loopback.
/// `STRATO_TEST_AGENT_BINARY` is the built agent, which stops the resolver when
/// no agent takes over.
@Suite(
    "Resolver process handover and recovery",
    .enabled(
        if: ProcessInfo.processInfo.environment["STRATO_TEST_COREDNS_BINARY"] != nil
            && ProcessInfo.processInfo.environment["STRATO_TEST_AGENT_BINARY"] != nil),
    .serialized, .timeLimit(.minutes(1))
)
struct ResolverUpdateLifecycleTests {
    @Test("DNS answers all through a stop and the next agent's first sync, and an emptied host stops answering")
    func handover() async throws {
        try await withHost { host, root in
            let path = root + "/dns"
            let logger = host.logger
            let supervisor = ResolverSupervisor(root: path, host: host, logger: logger)
            let successor = ResolverSupervisor(root: path, host: host, logger: logger)
            let request = Self.request(id: UUID())
            let agent = Agent(
                agentID: "resolver-test", webSocketURL: "ws://127.0.0.1:1/agent/ws",
                configuration: runtimeTestConfiguration(path: root, simulation: SimulationConfig(enabled: true)),
                logger: logger)
            await supervisor.reconcile(request)
            await agent.installResolverForLifecycleTest(supervisor)
            try await waitForAnswer()
            let pid = try #require(host.adoptable(root: path)?.pid)
            #expect(!host.isAlive(pid: pid, root: root), "another directory must not own the process")

            let failures = Task { try await countFailedLookups() }
            await agent.stop()
            await supervisor.reconcile(Self.request(id: UUID()))
            await successor.reconcile(nil)
            await successor.claim()
            await successor.reconcile(request)
            #expect(host.adoptable(root: path)?.pid == pid)
            try await Task.sleep(for: .seconds(1))
            failures.cancel()
            let lookups = try await failures.value
            #expect(lookups.failed == 0)
            #expect(lookups.answered > 10)

            // Also while OVN and Open vSwitch don't answer.
            let network = NetworkServiceLinux(resolverSupervisor: successor, logger: logger)
            _ = await network.reconcileNetworks(
                [], authoritative: false, networkController: nil, securityGroups: nil,
                portMemberships: [], metadataNetworks: nil, resolverNetworks: [],
                dnsZones: nil, siteUplink: nil)
            #expect(host.adoptable(root: path) == nil)
            #expect(!(try await answers()))
        }
    }

    @Test("DNS stops when the deadline passes without an agent")
    func expiry() async throws {
        try await withHost { host, root in
            let path = root + "/dns"
            let supervisor = ResolverSupervisor(root: path, host: host, logger: host.logger)
            await supervisor.reconcile(Self.request(id: UUID()))
            try await waitForAnswer()
            // An agent before this one left it half an hour ago, but for two seconds.
            _ = try ResolverHandover.begin(
                root: path,
                uptime: ProcessInfo.processInfo.systemUptime + 2 - ResolverHandover.limit)
            await supervisor.handOver()
            #expect(try await answers())
            try await Task.sleep(for: .seconds(4))
            #expect(host.adoptable(root: path) == nil)
            #expect(!(try await answers()))
        }
    }

    @Test("A CoreDNS whose program was replaced is started again from the new one", arguments: [true, false])
    func replacedProgram(samePath: Bool) async throws {
        try await withHost { host, root in
            // A copy, so that it can be replaced as an update does it.
            let program = root + "/coredns"
            try FileManager.default.copyItem(atPath: host.binaryPath, toPath: program)
            let path = root + "/dns"
            let request = Self.request(id: UUID())
            let old = ResolverProcessHost(
                binaryPath: program, logger: host.logger, agentBinaryPath: host.agentBinaryPath)
            let supervisor = ResolverSupervisor(root: path, host: old, logger: host.logger)
            await supervisor.reconcile(request)
            try await waitForAnswer()
            let pid = try #require(old.adoptable(root: path)?.pid)
            await supervisor.handOver()
            if samePath {
                try FileManager.default.copyItem(atPath: host.binaryPath, toPath: program + ".new")
                #expect(rename(program + ".new", program) == 0)
            }

            let new = samePath ? old : host
            let successor = ResolverSupervisor(root: path, host: new, logger: host.logger)
            let start = ContinuousClock.now
            await successor.reconcile(request)
            try await waitForAnswer()
            #expect(ContinuousClock.now - start < .seconds(2))
            let replacement = try #require(new.adoptable(root: path))
            #expect(replacement.pid != pid && !replacement.isOutdated)
            #expect(!ProcessRunner.isAlive(pid: pid))
        }
    }

    @Test("A CoreDNS behind a link that now leads to another one is still handed over")
    func movedLink() async throws {
        try await withHost { host, root in
            let files = FileManager.default
            for version in ["1", "2"] {
                try files.copyItem(atPath: host.binaryPath, toPath: root + "/coredns-" + version)
            }
            let link = root + "/coredns"
            try files.createSymbolicLink(atPath: link, withDestinationPath: root + "/coredns-1")
            let path = root + "/dns"
            let request = Self.request(id: UUID())
            let linked = ResolverProcessHost(
                binaryPath: link, logger: host.logger, agentBinaryPath: host.agentBinaryPath)
            let supervisor = ResolverSupervisor(root: path, host: linked, logger: host.logger)
            await supervisor.reconcile(request)
            try await waitForAnswer()
            try files.removeItem(atPath: link)
            try files.createSymbolicLink(atPath: link, withDestinationPath: root + "/coredns-2")

            await supervisor.handOver()
            #expect(try await answers())
            #expect(linked.adoptable(root: path)?.isOutdated == true)
            await ResolverSupervisor(root: path, host: linked, logger: host.logger).reconcile(request)
            try await waitForAnswer()
            #expect(linked.adoptable(root: path)?.isOutdated == false)
        }
    }

    /// Everything here runs CoreDNS in `<root>/dns`.
    private func withHost(_ test: (ResolverProcessHost, String) async throws -> Void) async throws {
        let environment = ProcessInfo.processInfo.environment
        let binary = try #require(environment["STRATO_TEST_COREDNS_BINARY"])
        let agent = try #require(environment["STRATO_TEST_AGENT_BINARY"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("resolver-life-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = ResolverProcessHost(
            binaryPath: binary, logger: Logger(label: "resolver-lifecycle"), agentBinaryPath: agent)
        let result: Result<Void, any Error>
        do { result = .success(try await test(host, root.path)) } catch { result = .failure(error) }
        let path = root.path + "/dns"
        for program in [binary, root.path + "/coredns"] {
            let host = ResolverProcessHost(binaryPath: program, logger: host.logger)
            if let left = host.adoptable(root: path) { await host.terminate(pid: left.pid, root: path) }
        }
        try result.get()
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
        for _ in 0..<50 {
            if try await answers() {
                serving = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(serving, "real resolver must answer the TXT zone before proceeding")
    }

    /// Asks without a pause until it is cancelled.
    private func countFailedLookups() async throws -> (answered: Int, failed: Int) {
        var (answered, failed) = (0, 0)
        while !Task.isCancelled {
            let serving = try await answers()
            if Task.isCancelled { break }
            if serving { answered += 1 } else { failed += 1 }
        }
        return (answered, failed)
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
    fileprivate func installResolverForLifecycleTest(_ supervisor: ResolverSupervisor) {
        resolverSupervisor = supervisor
    }
}
#endif
