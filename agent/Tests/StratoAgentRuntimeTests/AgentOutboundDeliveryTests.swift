import Foundation
import Logging
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentCore
@testable import StratoAgentRuntime

private final class OutboundFailureLog: Sendable {
    let messages = Mutex<[String]>([])
}

private struct OutboundFailureLogHandler: LogHandler {
    let capture: OutboundFailureLog
    var logLevel: Logger.Level = .trace
    var metadata: Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        capture.messages.withLock { $0.append(message.description) }
    }
}

@Suite("Agent outbound delivery")
struct AgentOutboundDeliveryTests {
    @Test("Unregistered console, log, and exec sends report the transport rejection")
    func unregisteredSendsAreObservable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = OutboundFailureLog()
        let logger = Logger(label: "outbound-test") { _ in OutboundFailureLogHandler(capture: capture) }
        let agent = Agent(
            agentID: "outbound-test", webSocketURL: "ws://127.0.0.1:1/agent/ws",
            configuration: runtimeTestConfiguration(path: directory.path, simulation: SimulationConfig(enabled: true)),
            logger: logger)
        await agent.installDisconnectedOutboundTestClient()
        #expect(await agent.protocolAgreement == nil)
        let id = UUID().uuidString
        await agent.sendVMLog(vmId: id, level: .info, eventType: .statusChange, message: "created")
        await agent.sendConsoleData(vmId: id, sessionId: id, data: Data([0, 255]))
        await agent.sendConsoleDisconnected(vmId: id, sessionId: id, reason: "closed")
        await agent.sendGuestExecClosed(sessionId: id, reason: "closed")
        let messages = capture.messages.withLock { $0 }
        #expect(messages.contains { $0.contains("Failed to send VM log") })
        #expect(messages.contains { $0.contains("Failed to send console data") })
        #expect(messages.contains { $0.contains("Failed to send console disconnected message") })
        #expect(messages.contains { $0.contains("Failed to send guest exec closed message") })
        await agent.stop()
    }

    /// What is queued for the control plane after `act`, in order.
    private func execAnswers(
        after event: SandboxExecEvent?, kind: GuestResourceKind = .sandbox,
        _ act: (Agent, String) async -> Void
    ) async throws -> [String] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = Agent(
            agentID: "outbound-test", webSocketURL: "ws://127.0.0.1:1/agent/ws",
            configuration: runtimeTestConfiguration(path: directory.path, simulation: SimulationConfig(enabled: true)),
            logger: Logger(label: "outbound-test"))
        let id = UUID().uuidString
        await agent.installGuestExecRoute(sessionId: id, kind: kind)
        let queued = agent.sandboxExecEventsContinuation
        if let event { queued.yield((id, kind, event)) }
        await act(agent, id)
        queued.finish()
        var answers: [String] = []
        for await (session, _, event) in agent.sandboxExecEvents where session == id {
            switch event {
            case .started: answers.append("started")
            case .output: answers.append("output")
            case .exited(let code): answers.append("exited \(code)")
            case .closed(let reason): answers.append("closed: \(reason ?? "")")
            }
        }
        await agent.stop()
        return answers
    }

    @Test("Stopping a sandbox command is confirmed after what it already reported")
    func sandboxCloseIsConfirmedInOrder() async throws {
        for event in [SandboxExecEvent.output(stream: "stdout", data: Data("x".utf8)), .exited(code: 3)] {
            let answers = try await execAnswers(after: event) { agent, id in
                await agent.handleGuestExecClose(GuestExecCloseMessage(sessionId: id, reason: "timed out"))
            }
            #expect(answers.count == 2)
            #expect(answers.last == "closed: timed out")
        }
        let vm = try await execAnswers(after: nil, kind: .virtualMachine) { agent, id in
            await agent.handleGuestExecClose(GuestExecCloseMessage(sessionId: id, reason: "timed out"))
        }
        #expect(vm.isEmpty)
    }

    @Test("Input for a sandbox command that just ended doesn't hide its exit code")
    func lateInputKeepsExitCode() async throws {
        let answers = try await execAnswers(after: .exited(code: 3)) { agent, id in
            await agent.handleGuestExecInput(GuestExecInputMessage(sessionId: id, eof: true))
            #expect(await agent.guestExecSessions[id] != nil)
        }
        #expect(answers == ["exited 3"])
    }

    @Test("The first ending of a command is the only one that is sent")
    func onlyFirstEndingIsSent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = OutboundFailureLog()
        let agent = Agent(
            agentID: "outbound-test", webSocketURL: "ws://127.0.0.1:1/agent/ws",
            configuration: runtimeTestConfiguration(path: directory.path, simulation: SimulationConfig(enabled: true)),
            logger: Logger(label: "outbound-test") { _ in OutboundFailureLogHandler(capture: capture) })
        await agent.installDisconnectedOutboundTestClient()
        let id = UUID().uuidString
        await agent.installGuestExecRoute(sessionId: id, kind: .sandbox)
        for event in [SandboxExecEvent.exited(code: 0), .closed(reason: "timed out")] {
            await agent.sendGuestExecEvent(sessionId: id, resourceKind: .sandbox, event: event)
        }
        // The client isn't connected, so an attempted message shows as a failure.
        let sent = capture.messages.withLock { messages in
            messages.count { $0.contains("Failed to send guest exec message") }
        }
        #expect(sent == 1)
        await agent.stop()
    }
}

extension Agent {
    fileprivate func installGuestExecRoute(sessionId: String, kind: GuestResourceKind) {
        guestExecSessions[sessionId] = GuestExecSessionRoute(resourceKind: kind, sessionKind: .interactive)
    }

    fileprivate func installDisconnectedOutboundTestClient() {
        websocketClient = StratoAgentRuntime.WebSocketClient(
            url: "ws://127.0.0.1:1/agent/ws", agent: self, logger: logger,
            inboundContinuation: inboundContinuation)
    }
}
