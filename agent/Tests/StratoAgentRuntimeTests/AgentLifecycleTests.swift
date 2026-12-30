import Foundation
import Logging
import ServiceLifecycle
import StratoAgentCore
import Synchronization
import Testing

@testable import StratoAgentRuntime

@Suite("Agent lifecycle", .timeLimit(.minutes(1)))
struct AgentLifecycleTests {
    private final class Journal: Sendable {
        private let entries = Mutex<[String]>([])

        var all: [String] { entries.withLock { $0 } }

        func note(_ entry: String) {
            entries.withLock { $0.append(entry) }
        }
    }

    /// What the lifecycle hands the agent to shut the group down with.
    private final class ShutdownTrigger: Sendable {
        private let trigger = Mutex<(@Sendable () async -> Void)?>(nil)

        func bind(_ trigger: @escaping @Sendable () async -> Void) {
            self.trigger.withLock { $0 = trigger }
        }

        func fire() async {
            let trigger = trigger.withLock { $0 }
            await trigger?()
        }
    }

    /// Never returns before `release` finishes, whatever cancels it.
    private static func ignoringCancellation(until release: AsyncStream<Void>) async {
        await Task { for await _ in release {} }.value
    }

    /// Stands in for the agent or for the telemetry export.
    private struct StubService: Service {
        var name: String
        var journal: Journal
        /// Yielded to once the group runs this.
        var started: AsyncStream<Void>.Continuation?
        /// Thrown instead of running.
        var failure: (any Error & Sendable)?
        /// A stop that waits for this and ignores everything else.
        var stuckUntil: AsyncStream<Void>?

        func run() async throws {
            if let failure { throw failure }
            started?.yield()
            try? await gracefulShutdown()
            if let stuckUntil { await AgentLifecycleTests.ignoringCancellation(until: stuckUntil) }
            journal.note(name)
        }
    }

    private struct StartupFailure: Error {}

    private let logger = Logger(label: "agent-lifecycle-test") { _ in SwiftLogNoOpLogHandler() }
    private let journal = Journal()
    private let trigger = ShutdownTrigger()

    /// A lifecycle around stand-ins, which traps no signals and exits nothing.
    private func makeLifecycle(
        agent: StubService, loops: [any Service] = [], updateRestartPending: Bool = false
    ) -> AgentLifecycle {
        var lifecycle = AgentLifecycle(
            telemetry: StubService(name: "telemetry-export", journal: journal), agent: agent, loops: loops,
            updateRestartPending: { updateRestartPending }, logger: logger)
        lifecycle.gracefulShutdownSignals = []
        lifecycle.bindShutdownTrigger = { [trigger] in trigger.bind($0) }
        lifecycle.exit = { _ in }
        return lifecycle
    }

    /// Runs it, and shuts it down the way the agent does once it has started.
    private func runAndShutDown(_ lifecycle: AgentLifecycle, started: AsyncStream<Void>) async -> Int32 {
        async let exitCode = lifecycle.run()
        _ = await started.first { _ in true }
        await trigger.fire()
        return await exitCode
    }

    @Test("A shutdown stops incoming work first, then the other loops, the agent, and telemetry last")
    func stopOrder() async {
        let loops = AgentBackgroundLoops(logger: logger)
        for loop in loops.services {
            loop.start { [journal, name = loop.name] in
                try? await Task.sleep(for: .seconds(3600))
                journal.note(name)
            }
        }
        let (started, signal) = AsyncStream<Void>.makeStream()
        let exitCode = await runAndShutDown(
            makeLifecycle(
                agent: StubService(name: "agent", journal: journal, started: signal), loops: loops.services),
            started: started)

        #expect(exitCode == 0)
        #expect(
            journal.all == [
                "inbound-messages", "sandbox-pumps", "lifecycle-pumps", "control-plane-reconnect",
                "network-reconnect", "upstream-watch", "dependency-observation", "host-setup", "resource-telemetry",
                "agent",
                "telemetry-export",
            ])
        // Stopped for good: the agent cannot start one again mid-teardown.
        #expect(!loops.controlPlaneReconnect.start {})
    }

    @Test("A loop that ignores its cancellation is left behind after its budget")
    func stuckLoop() async {
        let (release, releaseSignal) = AsyncStream<Void>.makeStream()
        defer { releaseSignal.finish() }
        let loops = AgentBackgroundLoops(logger: logger)
        loops.dependencyObservation.start { await Self.ignoringCancellation(until: release) }
        let (started, signal) = AsyncStream<Void>.makeStream()
        let exitCode = await runAndShutDown(
            makeLifecycle(
                agent: StubService(name: "agent", journal: journal, started: signal), loops: loops.services),
            started: started)

        #expect(exitCode == 0)
        #expect(journal.all == ["agent", "telemetry-export"])
    }

    @Test(
        "The watchdog ends a shutdown that is stuck, with the code a finished one would have had",
        arguments: [(false, Int32(0)), (true, AgentUpdater.restartExitCode)])
    func stuckShutdown(updateRestartPending: Bool, expected: Int32) async {
        let (release, releaseSignal) = AsyncStream<Void>.makeStream()
        let exits = Mutex<[Int32]>([])
        let (started, signal) = AsyncStream<Void>.makeStream()
        var lifecycle = makeLifecycle(
            agent: StubService(name: "agent", journal: journal, started: signal, stuckUntil: release),
            updateRestartPending: updateRestartPending)
        lifecycle.watchdogSeconds = 0.2
        // The real one does not return. Here it lets go of the agent instead,
        // so that the test can end.
        lifecycle.exit = { code in
            exits.withLock { $0.append(code) }
            releaseSignal.finish()
        }
        _ = await runAndShutDown(lifecycle, started: started)

        #expect(exits.withLock { $0 } == [expected])
    }

    @Test("A shutdown after a self-update exits with the code that makes the supervisor restart the agent")
    func selfUpdateExitCode() async {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let exitCode = await runAndShutDown(
            makeLifecycle(
                agent: StubService(name: "agent", journal: journal, started: signal), updateRestartPending: true),
            started: started)

        #expect(exitCode == AgentUpdater.restartExitCode)
        #expect(exitCode == 75)
    }

    @Test("An agent that fails takes the rest down with it and exits with 1, self-update or not")
    func failureExitCode() async {
        let exitCode = await makeLifecycle(
            agent: StubService(name: "agent", journal: journal, failure: StartupFailure()),
            updateRestartPending: true
        ).run()

        #expect(exitCode == 1)
        #expect(journal.all == ["telemetry-export"])
    }

    @Test("An agent that cannot start ends its group with exit code 1")
    func agentStartupFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-lifecycle-\(UUID())").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        // Another agent owns the state directory, which start() refuses first.
        let owner = try AgentStateDirectoryLock(at: root)
        let agent = Agent(
            agentID: "lifecycle-test", webSocketURL: "ws://127.0.0.1:1/agent/ws",
            configuration: runtimeTestConfiguration(path: root, simulation: SimulationConfig(enabled: true)),
            logger: logger)
        var lifecycle = AgentLifecycle(agent: agent, telemetry: nil, logger: logger)
        lifecycle.gracefulShutdownSignals = []
        lifecycle.exit = { _ in }

        let exitCode = await lifecycle.run()
        withExtendedLifetime(owner) {}

        #expect(exitCode == 1)
        #expect(await !agent.stopStarted)
    }

    @Test("An agent in a group shuts down through the group, and stops itself without one")
    func requestedShutdown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-lifecycle-\(UUID())").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let agent = Agent(
            agentID: "lifecycle-test", webSocketURL: "ws://127.0.0.1:1/agent/ws",
            configuration: runtimeTestConfiguration(path: root, simulation: SimulationConfig(enabled: true)),
            logger: logger)

        await agent.setShutdownTrigger { [journal] in journal.note("group shutdown") }
        await agent.requestShutdown()
        #expect(journal.all == ["group shutdown"])
        #expect(await !agent.stopStarted)

        await agent.clearShutdownTrigger()
        await agent.requestShutdown()
        #expect(await agent.stopFinished)
    }
}

extension Agent {
    fileprivate func clearShutdownTrigger() {
        shutdownTrigger = nil
    }
}
