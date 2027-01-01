import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore
@testable import StratoAgentRuntime

/// The records are written as JSON, as the guard and other versions see them.
@Suite("Agent after an update")
struct AgentUpdateReturnTests {
    private struct Lab {
        let directory: String
        let agent: Agent
        let id = UUID()

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
            try FileManager.default.createDirectory(
                atPath: directory + "/.agent-update", withIntermediateDirectories: true)
            agent = Agent(
                agentID: "return-test", webSocketURL: "ws://127.0.0.1:1/agent/ws",
                configuration: runtimeTestConfiguration(
                    path: directory, simulation: SimulationConfig(enabled: true), installMode: .supervisedBinary),
                logger: Logger(label: "update-return-test"))
        }

        func writeTrial(state: String, reason: String? = nil, binarySHA256: String) throws {
            var trial: [String: Any] = [
                "schemaVersion": 1, "id": id.uuidString, "targetVersion": "v2", "previousVersion": "v1",
                "artifactSHA256": "AB", "assignedAtMs": 1000, "binaryPath": "/usr/local/bin/strato-agent",
                "previousBinaryPath": "/usr/local/bin/strato-agent.prev", "binarySHA256": binarySHA256,
                "unit": "strato-agent.service", "state": state,
            ]
            trial["reason"] = reason
            try JSONSerialization.data(withJSONObject: trial)
                .write(to: URL(fileURLWithPath: directory + "/.agent-update/trial.json"))
        }

        func progress() throws -> [String: Any] {
            let data = try Data(contentsOf: URL(fileURLWithPath: directory + "/.agent-update/progress.json"))
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
    }

    private func withLab(_ test: (Lab) async throws -> Void) async throws {
        let lab = try Lab()
        defer { try? FileManager.default.removeItem(atPath: lab.directory) }
        try await test(lab)
        await lab.agent.stop()
    }

    private actor Attempts {
        private(set) var count = 0
        func add() { count += 1 }
    }

    @Test("The previous agent reports why it is back, and tries that version again only when somebody asks")
    func backAgain() async throws {
        try await withLab { lab in
            try lab.writeTrial(state: "wentBack", reason: "didn't start within 3 minutes", binarySHA256: "00")
            await lab.agent.joinAgentUpdate()
            let status = await lab.agent.autoUpdateStatus
            #expect(status?.disposition == ObservedAgentUpdateStatus.dispositionFailed)
            #expect(status?.targetVersion == "v2")
            #expect(status?.assignedAtMs == 1000)
            #expect(status?.reason == "went back to v1 because the new version didn't start within 3 minutes")

            let attempts = Attempts()
            let updater = AgentUpdater(
                logger: Logger(label: "update-return-test"), installMode: .supervisedBinary,
                binaryPath: lab.directory + "/strato-agent",
                download: { _, _ in
                    await attempts.add()
                    throw URLError(.notConnectedToInternet)
                })
            for (assignedAt, expected) in [(Int64(1000), 0), (2000, 1)] {
                await lab.agent.handleDesiredAgentUpdate(
                    DesiredAgentUpdate(
                        targetVersion: "v2", artifactURL: "https://example.test/agent", sha256: "ab",
                        artifactKind: .binary, assignedAtMs: assignedAt),
                    reportWorkloadStatus: false, updater: updater)
                #expect(await attempts.count == expected)
            }
        }
    }

    @Test("A new agent tells the guard what the control plane thinks of it")
    func onTrial() async throws {
        try await withLab { lab in
            try lab.writeTrial(
                state: "pending",
                binarySHA256: AgentUpdater.sha256Hex(ofFileAt: AgentUpdateParticipant.runningExecutable))
            await lab.agent.joinAgentUpdate()
            var progress = try lab.progress()
            #expect(progress["starts"] as? Int == 1)
            #expect(await lab.agent.autoUpdateStatus == nil)

            // A control plane that knows nothing about this, and one that is still looking.
            await lab.agent.handleAgentUpdateReview(nil)
            await lab.agent.handleAgentUpdateReview(AgentUpdateReview(verdict: .pending))
            progress = try lab.progress()
            #expect(progress["accepted"] == nil)
            await lab.agent.handleAgentUpdateReview(AgentUpdateReview(verdict: .goBack, reason: "lost tpm"))
            progress = try lab.progress()
            #expect(progress["accepted"] as? Bool == false)
            #expect(progress["reason"] as? String == "failed its health check: lost tpm")
            #expect(progress["trialID"] as? String == lab.id.uuidString)
        }
    }

    @Test("Whoever assigns another version ends the trial of this one")
    func anotherVersion() async throws {
        try await withLab { lab in
            try lab.writeTrial(
                state: "pending",
                binarySHA256: AgentUpdater.sha256Hex(ofFileAt: AgentUpdateParticipant.runningExecutable))
            await lab.agent.joinAgentUpdate()
            _ = await lab.agent.reasonToWaitForLastUpdate()
            let progress = try lab.progress()
            #expect(progress["accepted"] as? Bool == true)
        }
    }
}
