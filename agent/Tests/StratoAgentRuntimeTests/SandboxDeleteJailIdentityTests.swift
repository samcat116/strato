import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime

@Suite("Sandbox deletion without a recorded jail identity")
struct SandboxDeleteJailIdentityTests {
    /// The mock runtime does not jail, as when an operator turned the jailer
    /// off after the sandbox was created.
    @Test("An entry that may have been jailed is refused and kept", arguments: [nil, true] as [Bool?])
    func ambiguousEntryIsRefused(jailerUsed: Bool?) async throws {
        let (agent, id) = await makeAgent(jailerUsed: jailerUsed)

        await #expect(throws: SandboxRuntimeError.self) {
            try await agent.sandboxReconcileDelete(deletion(of: id))
        }
        #expect(await agent.hasSandboxEntry(id))
    }

    @Test("An entry recorded as unjailed is deleted")
    func unjailedEntryIsDeleted() async throws {
        let (agent, id) = await makeAgent(jailerUsed: false)

        try await agent.sandboxReconcileDelete(deletion(of: id))
        #expect(await !agent.hasSandboxEntry(id))
    }

    private func makeAgent(jailerUsed: Bool?) async -> (Agent, UUID) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let agent = Agent(
            agentID: "sandbox-delete-test", webSocketURL: "ws://127.0.0.1:8080/agent",
            configuration: runtimeTestConfiguration(path: root.path), logger: Logger(label: "sandbox-delete-test"))
        let id = UUID()
        await agent.installSandboxEntry(
            VMManifestEntry(sandboxSpec: Self.spec, jailUID: nil, jailerUsed: jailerUsed), id: id)
        return (agent, id)
    }

    private func deletion(of id: UUID) -> ReconcileWorkItem {
        ReconcileWorkItem(
            kind: .sandbox, id: id.uuidString, generation: 2, steps: [.delete],
            target: .sandbox(
                DesiredSandboxState(sandboxId: id, spec: Self.spec, desiredStatus: .stopped, generation: 2)))
    }

    private static let spec = SandboxSpec(image: "test", cpus: 1, memoryBytes: 128 * 1024 * 1024)
}

extension Agent {
    fileprivate func installSandboxEntry(_ entry: VMManifestEntry, id: UUID) {
        sandboxRuntime = MockSandboxRuntime(logger: Logger(label: "sandbox-delete-mock"))
        managedSandboxes[id.uuidString] = entry
    }

    fileprivate func hasSandboxEntry(_ id: UUID) -> Bool {
        managedSandboxes[id.uuidString] != nil
    }
}
