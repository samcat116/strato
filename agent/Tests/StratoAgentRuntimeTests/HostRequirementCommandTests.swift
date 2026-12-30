import ArgumentParser
import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore
@testable import StratoAgentRuntime

@Suite("Host check of the agent")
struct HostRequirementCommandTests {
    @Test("Every minimum version in the catalog can be checked before an update")
    func minimumsAreReadable() {
        let minimums = HostSoftwareCatalog.document.software.filter { $0.versionPolicy.minimum != nil }.map(\.id)
        #expect(!minimums.isEmpty)
        #expect(minimums.allSatisfy { HostRequirementCheck.ReadableProgram(rawValue: $0) != nil })
    }

    @Test("The next agent gets the options of this one")
    func passesOptionsOn() throws {
        let options = ["--config-file", "/etc/strato/config.toml", "--agent-id", "host-1", "--debug"]
        for arguments in [["/usr/local/bin/strato-agent"] + options, ["strato-agent", "run"] + options] {
            #expect(AgentUpdateHostCheck.forThisProcess(arguments: arguments).options == options)
        }
        let command = try StratoAgent.parseAsRoot(["check-host"] + options)
        #expect((command as? StratoAgent.CheckHost)?.options.configFile == "/etc/strato/config.toml")
        #expect(try StratoAgent.parseAsRoot(["update-contract"]) is StratoAgent.UpdateContract)
    }

    @Test("A config that this version can't read is a problem of the host")
    func unreadableConfig() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try "network_mode = 7\n".write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let report = await HostRequirementCheck.report(for: try AgentOptions.parse(["--config-file", path]))
        #expect(report.problems.map(\.id) == ["config"])
    }

    @Test("A simulated agent needs nothing from the host")
    func simulated() async throws {
        #expect(await HostRequirementCheck.report(for: try AgentOptions.parse(["--simulate"])).problems.isEmpty)
    }
}

@Suite("Trying an agent update again")
struct AgentUpdateRetryTests {
    private actor Attempts {
        private(set) var count = 0
        func add() { count += 1 }
    }

    @Test("A failed artifact is tried again only when the update is assigned again")
    func retriesOnNewAssignment() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let binary = directory + "/strato-agent"
        try "old".write(toFile: binary, atomically: true, encoding: .utf8)
        let logger = Logger(label: "update-retry-test")
        let agent = Agent(
            agentID: "retry-test", webSocketURL: "ws://127.0.0.1:1/agent/ws",
            configuration: runtimeTestConfiguration(
                path: directory, simulation: SimulationConfig(enabled: true), installMode: .supervisedBinary),
            logger: logger)
        let attempts = Attempts()
        let updater = AgentUpdater(
            logger: logger, installMode: .supervisedBinary, binaryPath: binary,
            download: { _, _ in
                await attempts.add()
                throw URLError(.notConnectedToInternet)
            })
        func assign(at milliseconds: Int64?) async {
            await agent.handleDesiredAgentUpdate(
                DesiredAgentUpdate(
                    targetVersion: "retry-target", artifactURL: "https://example.test/agent", sha256: "ab",
                    artifactKind: .binary, assignedAtMs: milliseconds),
                reportWorkloadStatus: false, updater: updater)
        }

        await assign(at: nil)
        await assign(at: nil)
        #expect(await attempts.count == 1)
        await assign(at: 1000)
        await assign(at: 1000)
        await assign(at: 999)
        #expect(await attempts.count == 2)
        #expect(await agent.autoUpdateStatus?.assignedAtMs == 1000)
        await assign(at: 2000)
        #expect(await attempts.count == 3)
        #expect(await agent.autoUpdateStatus?.assignedAtMs == 2000)
        #expect(await agent.autoUpdateStatus?.disposition == ObservedAgentUpdateStatus.dispositionFailed)
        await agent.stop()
    }
}
