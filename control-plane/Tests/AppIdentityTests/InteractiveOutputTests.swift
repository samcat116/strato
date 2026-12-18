import Foundation
import Logging
import NIOConcurrencyHelpers
import StratoShared
import Synchronization
import Testing
import Vapor

import AppTestSupport
@testable import App

/// A browser socket under test control: writes are held until released, or
/// failed, so a stalled or broken browser can be reproduced without a network.
final class ScriptedBrowserSink: BrowserFrameSink, @unchecked Sendable {
    struct Failed: Error {}

    private let lock = NIOLock()
    private var pending: [(@Sendable (Result<Void, any Error>) -> Void)] = []
    private var _written: [BrowserFrame] = []
    private var stalled: Bool

    init(stalled: Bool) {
        self.stalled = stalled
    }

    var written: [BrowserFrame] { lock.withLock { _written } }
    var pendingCount: Int { lock.withLock { pending.count } }

    func send(_ frame: BrowserFrame, completion: @escaping @Sendable (Result<Void, any Error>) -> Void) {
        let completeNow = lock.withLock { () -> Bool in
            _written.append(frame)
            if stalled { pending.append(completion) }
            return !stalled
        }
        if completeNow { completion(.success(())) }
    }

    /// The browser starts reading again: every held write completes.
    func drain() {
        let completions = lock.withLock { () -> [(@Sendable (Result<Void, any Error>) -> Void)] in
            defer { pending.removeAll() }
            return pending
        }
        for completion in completions { completion(.success(())) }
    }

    /// The socket breaks: every held write fails.
    func failPending() {
        let completions = lock.withLock { () -> [(@Sendable (Result<Void, any Error>) -> Void)] in
            defer { pending.removeAll() }
            return pending
        }
        for completion in completions { completion(.failure(Failed())) }
    }
}

@Suite("Bounded interactive output (STR-330)")
struct InteractiveOutputTests {
    private static let small = InteractiveOutputLimits(
        sessionBytes: 64, sessionFrames: 4, replicaBytes: 100, replicaSessions: 2)

    private func admission(_ limits: InteractiveOutputLimits = Self.small) -> InteractiveSessionAdmission {
        InteractiveSessionAdmission(limits: limits, logger: Logger(label: "interactive-output-test"))
    }

    @Test("A stalled browser holds output at the session bound, then the session fails once")
    func stalledBrowserStaysBounded() {
        let admission = admission()
        let sink = ScriptedBrowserSink(stalled: true)
        let failures = Mutex<[BoundedBrowserOutput.Failure]>([])
        let output = BoundedBrowserOutput(sink: sink, admission: admission) { failure in
            failures.withLock { $0.append(failure) }
        }

        // 4 frames of 16 bytes fill both the frame and byte budget exactly.
        for _ in 0..<4 { #expect(output.send(.binary(Array(repeating: 0x41, count: 16)))) }
        #expect(output.outstanding.bytes == 64)
        #expect(output.outstanding.frames == 4)

        // One more frame is refused rather than queued, and nothing reached
        // the sink beyond the bound.
        #expect(!output.send(.binary([0x42])))
        #expect(sink.written.count == 4)
        #expect(failures.withLock { $0 } == [.sessionBudgetExceeded])

        // Later output after failure is refused silently, not re-reported.
        #expect(!output.send(.binary([0x43])))
        #expect(failures.withLock { $0.count } == 1)
        #expect(admission.snapshot.queuedBytes == 64)

        // When the held writes eventually resolve, the replica budget is
        // returned in full.
        sink.failPending()
        #expect(output.outstanding.bytes == 0)
        #expect(admission.snapshot.queuedBytes == 0)
        #expect(failures.withLock { $0.count } == 1)
    }

    @Test("Many tiny frames are bounded by the frame budget, not only by bytes")
    func tinyFramesAreBounded() {
        let sink = ScriptedBrowserSink(stalled: true)
        let failures = Mutex<[BoundedBrowserOutput.Failure]>([])
        let output = BoundedBrowserOutput(sink: sink, admission: admission()) { failure in
            failures.withLock { $0.append(failure) }
        }
        for _ in 0..<4 { #expect(output.send(.binary([0x01]))) }
        #expect(!output.send(.binary([0x01])))
        #expect(output.outstanding == (bytes: 4, frames: 4))
        #expect(failures.withLock { $0 } == [.sessionBudgetExceeded])
    }

    @Test("A browser that keeps up is never cut off, and frames arrive in order")
    func healthyBrowserStreams() {
        let sink = ScriptedBrowserSink(stalled: false)
        let failures = Mutex(0)
        let output = BoundedBrowserOutput(sink: sink, admission: admission()) { _ in
            failures.withLock { $0 += 1 }
        }
        let frames: [BrowserFrame] = (0..<200).map { .binary([UInt8($0 % 256)]) } + [.text("ready")]
        for frame in frames { #expect(output.send(frame)) }
        #expect(sink.written == frames)
        #expect(failures.withLock { $0 } == 0)
        #expect(output.outstanding == (bytes: 0, frames: 0))
    }

    @Test("A failed browser write ends the session")
    func writeFailureEndsSession() {
        let sink = ScriptedBrowserSink(stalled: true)
        let failures = Mutex<[BoundedBrowserOutput.Failure]>([])
        let output = BoundedBrowserOutput(sink: sink, admission: admission()) { failure in
            failures.withLock { $0.append(failure) }
        }
        #expect(output.send(.binary([1, 2, 3])))
        sink.failPending()
        let recorded = failures.withLock { $0 }
        #expect(recorded.count == 1)
        guard case .writeFailed = recorded.first else {
            Issue.record("expected a write failure, got \(recorded)")
            return
        }
        #expect(!output.send(.binary([4])))
        #expect(failures.withLock { $0.count } == 1)
    }

    @Test("A session closed by its owner stops accepting without reporting a failure")
    func ownerCloseIsQuiet() {
        let sink = ScriptedBrowserSink(stalled: true)
        let failures = Mutex(0)
        let output = BoundedBrowserOutput(sink: sink, admission: admission()) { _ in
            failures.withLock { $0 += 1 }
        }
        #expect(output.send(.binary([1])))
        output.close()
        #expect(!output.send(.binary([2])))
        sink.failPending()
        #expect(failures.withLock { $0 } == 0)
        #expect(output.outstanding == (bytes: 0, frames: 0))
    }

    @Test("The replica byte budget is shared: one stalled session cannot starve the rest forever")
    func replicaBudgetIsShared() {
        let admission = admission()
        let stalled = ScriptedBrowserSink(stalled: true)
        let healthy = ScriptedBrowserSink(stalled: true)
        let stalledFailures = Mutex<[BoundedBrowserOutput.Failure]>([])
        let healthyFailures = Mutex<[BoundedBrowserOutput.Failure]>([])
        let first = BoundedBrowserOutput(sink: stalled, admission: admission) { failure in
            stalledFailures.withLock { $0.append(failure) }
        }
        let second = BoundedBrowserOutput(sink: healthy, admission: admission) { failure in
            healthyFailures.withLock { $0.append(failure) }
        }
        // 60 + 40 = the replica's 100 bytes.
        #expect(first.send(.binary(Array(repeating: 0, count: 60))))
        #expect(second.send(.binary(Array(repeating: 0, count: 40))))
        // The next byte anywhere exceeds the replica ceiling; it ends the
        // session that asked for it.
        #expect(!second.send(.binary([0])))
        #expect(healthyFailures.withLock { $0 } == [.replicaBudgetExceeded])
        #expect(admission.snapshot.queuedBytes == 100)
        healthy.drain()
        #expect(admission.snapshot.queuedBytes == 60)
        #expect(stalledFailures.withLock { $0.isEmpty })
    }

    @Test("The replica session ceiling refuses excess sessions and records the refusal")
    func sessionCeilingRefuses() {
        let admission = admission()
        let first = admission.admit(.serialConsole)
        let second = admission.admit(.exec)
        #expect(first != nil)
        #expect(second != nil)
        #expect(admission.admit(.graphicsConsole) == nil)
        #expect(admission.snapshot == .init(sessions: 2, queuedBytes: 0, refusedSessions: 1))

        // Release is idempotent, so overlapping teardown paths cannot free a
        // slot twice.
        first?.release()
        first?.release()
        #expect(admission.snapshot.sessions == 1)
        #expect(admission.admit(.serialConsole) != nil)
        #expect(admission.snapshot.sessions == 2)
    }
}

@Suite("Interactive session managers under output pressure (STR-330)", .serialized, .postgresFixture)
final class InteractiveSessionPressureTests: BaseTestCase {
    private static let small = InteractiveOutputLimits(
        sessionBytes: 32, sessionFrames: 8, replicaBytes: 1024, replicaSessions: 3)

    private func install(_ limits: InteractiveOutputLimits, on app: Application) {
        app.interactiveSessionAdmission = InteractiveSessionAdmission(limits: limits, logger: app.logger)
    }

    @Test(
        "A stalled console browser closes its session and leaves nothing registered",
        arguments: [ConsoleStream.serial, .vnc])
    func stalledConsoleCloses(stream: ConsoleStream) async throws {
        try await withTestApp { app in
            install(Self.small, on: app)
            let manager = app.consoleSessionManager
            let vmId = UUID().uuidString
            let owner = agentKey("console-agent")
            let sink = ScriptedBrowserSink(stalled: true)
            let sessionId: String
            switch stream {
            case .vnc:
                let userId = UUID().uuidString
                let pending = manager.createPendingVNCSession(vmId: vmId, agentKey: owner, userId: userId)
                sessionId = pending.sessionId
                try manager.attachVNCSession(
                    sessionId: sessionId, vmId: vmId, userId: userId, websocket: nil, outputSink: sink)
            default:
                sessionId = UUID().uuidString
                try manager.createSession(
                    sessionId: sessionId, vmId: vmId, agentKey: owner, userId: nil, websocket: nil,
                    outputSink: sink)
            }
            #expect(app.interactiveSessionAdmission.snapshot.sessions == 1)

            manager.notifyFrontendReady(sessionId: sessionId, fromAgentKey: owner)
            for _ in 0..<20 {
                manager.routeToFrontend(
                    vmId: vmId, sessionId: sessionId, data: Data(repeating: 0x41, count: 8), fromAgentKey: owner)
            }

            // The bound held: only what fit was ever handed to the socket.
            let written = sink.written.reduce(0) { $0 + $1.byteCount }
            #expect(written <= Self.small.sessionBytes)
            // The session is gone and its slot is free; the agent was asked to
            // close its bridge (there is no agent socket here, so that send is
            // logged and dropped).
            #expect(!manager.hasSession(sessionId: sessionId))
            #expect(manager.getSessionsForVM(vmId: vmId).isEmpty)
            #expect(app.interactiveSessionAdmission.snapshot.sessions == 0)

            // Late output for the aborted session goes nowhere.
            manager.routeToFrontend(vmId: vmId, sessionId: sessionId, data: Data([1]), fromAgentKey: owner)
            #expect(sink.written.reduce(0) { $0 + $1.byteCount } == written)
            sink.failPending()
            #expect(app.interactiveSessionAdmission.snapshot.queuedBytes == 0)
        }
    }

    @Test("A second serial attach supersedes the first; graphics viewers coexist")
    func serialHasOneOwner() async throws {
        try await withTestApp { app in
            let manager = app.consoleSessionManager
            let vmId = UUID().uuidString
            let owner = agentKey("console-agent")
            let first = UUID().uuidString
            let second = UUID().uuidString
            try manager.createSession(sessionId: first, vmId: vmId, agentKey: owner, userId: nil, websocket: nil)
            let userId = UUID().uuidString
            let graphics = manager.createPendingVNCSession(vmId: vmId, agentKey: owner, userId: userId)
            try manager.attachVNCSession(
                sessionId: graphics.sessionId, vmId: vmId, userId: userId, websocket: nil)

            try manager.createSession(sessionId: second, vmId: vmId, agentKey: owner, userId: nil, websocket: nil)

            #expect(!manager.hasSession(sessionId: first))
            #expect(manager.hasSession(sessionId: second))
            // The graphics console is a separate surface and is untouched.
            #expect(manager.hasSession(sessionId: graphics.sessionId))
            #expect(Set(manager.getSessionsForVM(vmId: vmId).map(\.sessionId)) == [second, graphics.sessionId])

            // The agent's own eviction report for the superseded session is an
            // ordinary no-op, and does not disturb the new owner.
            manager.closeSession(sessionId: first, fromAgentKey: owner, reason: ConsoleSessionManager.supersededReason)
            #expect(manager.hasSession(sessionId: second))

            // A second graphics viewer is supported, not superseded.
            let other = manager.createPendingVNCSession(vmId: vmId, agentKey: owner, userId: userId)
            try manager.attachVNCSession(sessionId: other.sessionId, vmId: vmId, userId: userId, websocket: nil)
            #expect(manager.hasSession(sessionId: graphics.sessionId))
            #expect(manager.hasSession(sessionId: other.sessionId))
            #expect(app.interactiveSessionAdmission.snapshot.sessions == 3)
        }
    }

    @Test("A superseded serial session never dispatches its connect after the newer one")
    func supersededSerialConnectIsNotDispatched() async throws {
        try await withTestApp { app in
            let manager = app.consoleSessionManager
            let vmId = UUID().uuidString
            let owner = agentKey("console-agent")
            let first = UUID().uuidString
            let second = UUID().uuidString
            try manager.createSession(sessionId: first, vmId: vmId, agentKey: owner, userId: nil, websocket: nil)
            try manager.createSession(sessionId: second, vmId: vmId, agentKey: owner, userId: nil, websocket: nil)

            // The newer session dispatches (there is no agent socket here, so
            // the attempt surfaces as agentNotConnected).
            await #expect(throws: ConsoleSessionError.self) {
                try await manager.sendConsoleConnect(sessionId: second, vmId: vmId, agentKey: owner)
            }
            // The superseded controller's late connect is dropped before it
            // reaches the agent, so it cannot evict the new owner.
            #expect(try await !manager.sendConsoleConnect(sessionId: first, vmId: vmId, agentKey: owner))
            #expect(manager.hasSession(sessionId: second))
        }
    }

    @Test("A reserved exec slot is carried into the attach rather than admitted twice")
    func reservedExecSlot() async throws {
        try await withTestApp { app in
            install(Self.small, on: app)
            let exec = app.guestExecSessionManager
            let userId = UUID().uuidString
            let pending = exec.createPendingSession(
                resourceKind: .sandbox, resourceId: UUID().uuidString, agentKey: agentKey("exec-agent"),
                userId: userId, command: ["/bin/sh"], env: nil, workingDir: nil, tty: false, rows: nil, cols: nil)
            let reserved = try exec.reserveExecCapacity()
            #expect(app.interactiveSessionAdmission.snapshot.sessions == 1)
            _ = try exec.attachSession(
                sessionId: pending.sessionId, resourceKind: .sandbox, resourceId: pending.resourceId,
                userId: userId, websocket: nil, reservedLease: reserved)
            #expect(app.interactiveSessionAdmission.snapshot.sessions == 1)
            // The session's teardown frees the slot once; a later release of
            // the same reservation by an error path is a no-op.
            await exec.endSession(sessionId: pending.sessionId, outcome: .refused, reason: "test")
            #expect(app.interactiveSessionAdmission.snapshot.sessions == 0)
            reserved.release()
            #expect(app.interactiveSessionAdmission.snapshot.sessions == 0)
            #expect(app.interactiveSessionAdmission.snapshot.refusedSessions == 0)
        }
    }

    @Test("Console and exec share the replica session ceiling")
    func sharedCeiling() async throws {
        try await withTestApp { app in
            install(Self.small, on: app)
            let consoles = app.consoleSessionManager
            let owner = agentKey("console-agent")
            for _ in 0..<3 {
                try consoles.createSession(
                    sessionId: UUID().uuidString, vmId: UUID().uuidString, agentKey: owner, userId: nil,
                    websocket: nil)
            }
            #expect(throws: ConsoleSessionError.self) {
                try consoles.createSession(
                    sessionId: UUID().uuidString, vmId: UUID().uuidString, agentKey: owner, userId: nil,
                    websocket: nil)
            }

            let exec = app.guestExecSessionManager
            let userId = UUID().uuidString
            let pending = exec.createPendingSession(
                resourceKind: .sandbox, resourceId: UUID().uuidString, agentKey: owner, userId: userId,
                command: ["/bin/sh"], env: nil, workingDir: nil, tty: false, rows: nil, cols: nil)
            #expect(throws: GuestExecSessionError.capacityExceeded) {
                try exec.attachSession(
                    sessionId: pending.sessionId, resourceKind: .sandbox, resourceId: pending.resourceId,
                    userId: userId, websocket: nil)
            }
            // A refused attach leaves the pending session for a retry.
            #expect(exec.hasPendingSession(sessionId: pending.sessionId))
            #expect(app.interactiveSessionAdmission.snapshot.refusedSessions == 2)
        }
    }

    @Test(
        "A stalled exec browser terminates the session in either output mode",
        arguments: [GuestExecOutputMode.raw, .multiplexed])
    func stalledExecTerminates(mode: GuestExecOutputMode) async throws {
        try await withTestApp { app in
            install(Self.small, on: app)
            let exec = app.guestExecSessionManager
            let owner = agentKey("exec-agent")
            let userId = UUID().uuidString
            let pending = exec.createPendingSession(
                resourceKind: .sandbox, resourceId: UUID().uuidString, agentKey: owner, userId: userId,
                command: ["/bin/sh"], env: nil, workingDir: nil, tty: false, rows: nil, cols: nil,
                outputMode: mode)
            let sink = ScriptedBrowserSink(stalled: true)
            _ = try exec.attachSession(
                sessionId: pending.sessionId, resourceKind: .sandbox, resourceId: pending.resourceId,
                userId: userId, websocket: nil, outputSink: sink)
            let reasons = Mutex<[String]>([])
            exec.setTerminationHandler(sessionId: pending.sessionId) { reason in
                reasons.withLock { $0.append(reason) }
            }

            for _ in 0..<20 {
                exec.handleOutput(
                    sessionId: pending.sessionId, fromAgentKey: owner, stream: "stdout",
                    data: Data(repeating: 0x41, count: 7))
            }

            #expect(sink.written.reduce(0) { $0 + $1.byteCount } <= Self.small.sessionBytes)
            if mode == .multiplexed, case .binary(let first) = sink.written.first {
                #expect(first.first == 0x01)
            }
            // Exactly one termination, carrying the overflow reason; the
            // controller's pump turns it into an agent close and a removal.
            #expect(
                reasons.withLock { $0 } == [BoundedBrowserOutput.Failure.sessionBudgetExceeded.userMessage])
            await exec.endSession(sessionId: pending.sessionId, outcome: .terminated, reason: "test")
            #expect(exec.getSession(sessionId: pending.sessionId) == nil)
            #expect(app.interactiveSessionAdmission.snapshot.sessions == 0)
            sink.failPending()
            #expect(app.interactiveSessionAdmission.snapshot.queuedBytes == 0)
        }
    }

    @Test("A failed exec browser write terminates the session")
    func execWriteFailureTerminates() async throws {
        try await withTestApp { app in
            let exec = app.guestExecSessionManager
            let owner = agentKey("exec-agent")
            let userId = UUID().uuidString
            let pending = exec.createPendingSession(
                resourceKind: .sandbox, resourceId: UUID().uuidString, agentKey: owner, userId: userId,
                command: ["/bin/sh"], env: nil, workingDir: nil, tty: false, rows: nil, cols: nil)
            let sink = ScriptedBrowserSink(stalled: true)
            _ = try exec.attachSession(
                sessionId: pending.sessionId, resourceKind: .sandbox, resourceId: pending.resourceId,
                userId: userId, websocket: nil, outputSink: sink)
            let reasons = Mutex<[String]>([])
            exec.setTerminationHandler(sessionId: pending.sessionId) { reason in
                reasons.withLock { $0.append(reason) }
            }
            exec.handleOutput(sessionId: pending.sessionId, fromAgentKey: owner, stream: "stdout", data: Data([1]))
            sink.failPending()
            #expect(
                reasons.withLock { $0 }
                    == [BoundedBrowserOutput.Failure.writeFailed("").userMessage])
        }
    }
}
