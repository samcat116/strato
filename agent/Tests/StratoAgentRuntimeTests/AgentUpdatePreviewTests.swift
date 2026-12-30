import Foundation
import Logging
import NIOConcurrencyHelpers
import StratoShared
import Testing

@testable import StratoAgentCore
@testable import StratoAgentRuntime

@Suite("What an update would do to an agent's host")
struct AgentUpdatePreviewTests {
    private static func question(_ requestedAtMs: Int64, sha256: String = "ab") -> DesiredAgentUpdate {
        DesiredAgentUpdate(
            targetVersion: "v2", artifactURL: "https://example.test/agent", sha256: sha256, artifactKind: .binary,
            assignedAtMs: requestedAtMs)
    }

    private func withAgent(
        _ test: (Agent, AgentUpdater, _ downloads: @Sendable () -> Int) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let binary = directory + "/strato-agent"
        try "old agent".write(toFile: binary, atomically: true, encoding: .utf8)
        let agent = Agent(
            agentID: "preview-test", webSocketURL: "ws://127.0.0.1:1/agent/ws",
            configuration: runtimeTestConfiguration(
                path: directory, simulation: SimulationConfig(enabled: true), installMode: .supervisedBinary),
            logger: Logger(label: "preview-test"))
        let downloads = NIOLockedValueBox(0)
        let updater = AgentUpdater(
            logger: Logger(label: "preview-test"), installMode: .supervisedBinary, binaryPath: binary,
            download: { _, destination in
                downloads.withLockedValue { $0 += 1 }
                try "#!/bin/sh\n[ \"$1\" = --version ] || exit 64\n".write(
                    toFile: destination, atomically: true, encoding: .utf8)
            })
        try await test(agent, updater) { downloads.withLockedValue { $0 } }
        #expect(try String(contentsOfFile: binary, encoding: .utf8) == "old agent")
        await agent.stop()
    }

    @Test("Each question is answered once, until nobody asks")
    func answersOnce() async throws {
        let sha256 = "f5a5fd42d16a20302798ef6ed309979b43003d2320d9f0e8ea9831a92759fb4b"
        try await withAgent { agent, updater, downloads in
            for _ in 0..<2 {
                await agent.handlePreviewedAgentUpdate(Self.question(5, sha256: sha256), updater: updater)
                await agent.updatePreviewTask?.value
            }
            #expect(downloads() == 1)
            let answer = try #require(await agent.updatePreview)
            #expect(answer.targetVersion == "v2" && answer.requestedAtMs == 5)
            // The file isn't the one that was asked about.
            #expect(answer.failure.hasPrefix("artifact checksum mismatch"))

            await agent.handlePreviewedAgentUpdate(Self.question(6, sha256: sha256), updater: updater)
            await agent.updatePreviewTask?.value
            #expect(downloads() == 2)
            #expect(await agent.updatePreview?.requestedAtMs == 6)

            await agent.handlePreviewedAgentUpdate(nil)
            #expect(await agent.updatePreview == nil)
        }
    }
}
