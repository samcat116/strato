import Foundation
import Metrics
import NIOConcurrencyHelpers
import NIOCore
import NIOWebSocket
import Vapor

// MARK: - Limits

/// Ceilings for browser-facing console and exec output on one control-plane
/// replica (STR-330).
///
/// The agent already bounds what it queues toward the control plane
/// (`OrderedByteRelay`, 4 MiB or 1,024 chunks per session). These bound the
/// next hop: bytes this replica has handed to a browser WebSocket that the
/// browser has not yet accepted. Without them a stalled tab moves the agent's
/// backlog into this process instead of stopping it.
struct InteractiveOutputLimits: Sendable, Equatable {
    /// Queued plus in-flight bytes for one session's browser socket. Matches
    /// the agent relay, so neither hop can absorb more than the other.
    var sessionBytes: Int
    /// Queued plus in-flight frames for one session. Bounds tiny frames, which
    /// cost far more than their payload in NIO's write queue.
    var sessionFrames: Int
    /// Queued plus in-flight bytes across every interactive session on this
    /// replica.
    var replicaBytes: Int
    /// Attached console, graphics-console, and exec sessions on this replica.
    var replicaSessions: Int

    static let standard = InteractiveOutputLimits(
        sessionBytes: 4 * 1024 * 1024,
        sessionFrames: 1024,
        replicaBytes: 256 * 1024 * 1024,
        replicaSessions: 1024
    )
}

/// The kinds of interactive session that share the replica ceiling. Used only
/// as a bounded telemetry and log dimension.
enum InteractiveSessionKind: String, Sendable {
    case serialConsole = "serial_console"
    case graphicsConsole = "graphics_console"
    case exec
}

// MARK: - Replica-wide admission

/// The one replica-wide ceiling for interactive sessions and their browser
/// output (STR-330).
///
/// Sessions are admitted against a count; output is admitted against a byte
/// budget shared by all sessions. Both refusals are recorded as metrics and
/// logged, so pressure is visible before users report it.
final class InteractiveSessionAdmission: @unchecked Sendable {
    private struct State {
        var sessions = 0
        var queuedBytes = 0
        var refusedSessions = 0
    }

    struct Snapshot: Sendable, Equatable {
        let sessions: Int
        let queuedBytes: Int
        let refusedSessions: Int
    }

    let limits: InteractiveOutputLimits
    private let logger: Logger
    private let metricsFactory: (any MetricsFactory)?
    private let state = NIOLockedValueBox(State())

    /// `metricsFactory` is for tests; production records to the global
    /// metrics system.
    init(
        limits: InteractiveOutputLimits = .standard, logger: Logger,
        metricsFactory: (any MetricsFactory)? = nil
    ) {
        self.limits = limits
        self.logger = logger
        self.metricsFactory = metricsFactory
    }

    var snapshot: Snapshot {
        state.withLockedValue {
            Snapshot(sessions: $0.sessions, queuedBytes: $0.queuedBytes, refusedSessions: $0.refusedSessions)
        }
    }

    /// Reserve a session slot, or nil when the replica is at its ceiling. The
    /// refusal is counted and logged here, so every caller records it the
    /// same way.
    func admit(_ kind: InteractiveSessionKind) -> InteractiveSessionLease? {
        let admitted = state.withLockedValue { state -> (Bool, Int, Int) in
            guard state.sessions < limits.replicaSessions else {
                state.refusedSessions += 1
                return (false, state.sessions, state.queuedBytes)
            }
            state.sessions += 1
            return (true, state.sessions, state.queuedBytes)
        }
        Telemetry.recordInteractiveSessionPressure(
            sessions: admitted.1, queuedBytes: admitted.2, factory: metricsFactory)
        guard admitted.0 else {
            Telemetry.interactiveSessionRefused(kind: kind.rawValue, reason: "session_limit", factory: metricsFactory)
            logger.warning(
                "Refusing interactive session: replica session ceiling reached",
                metadata: [
                    "strato.session.kind": .string(kind.rawValue),
                    "limit": .stringConvertible(limits.replicaSessions),
                ])
            return nil
        }
        return InteractiveSessionLease(admission: self)
    }

    fileprivate func releaseSession() {
        let (sessions, bytes) = state.withLockedValue { state -> (Int, Int) in
            state.sessions = max(0, state.sessions - 1)
            return (state.sessions, state.queuedBytes)
        }
        Telemetry.recordInteractiveSessionPressure(sessions: sessions, queuedBytes: bytes, factory: metricsFactory)
    }

    /// Reserve replica-wide output bytes; false when the shared budget is spent.
    ///
    /// The queued-bytes gauge is published under the lock on every change, so
    /// concurrent reservations cannot leave an older value as the last one
    /// recorded.
    fileprivate func reserveBytes(_ count: Int) -> Bool {
        state.withLockedValue { state in
            guard count <= limits.replicaBytes - state.queuedBytes else { return false }
            state.queuedBytes += count
            Telemetry.recordInteractiveQueuedBytes(state.queuedBytes, factory: metricsFactory)
            return true
        }
    }

    fileprivate func releaseBytes(_ count: Int) {
        state.withLockedValue { state in
            state.queuedBytes = max(0, state.queuedBytes - count)
            Telemetry.recordInteractiveQueuedBytes(state.queuedBytes, factory: metricsFactory)
        }
    }
}

/// One admitted session slot. Releasing is idempotent, so every teardown path
/// can release without coordinating with the others.
final class InteractiveSessionLease: Sendable {
    private let admission: InteractiveSessionAdmission
    private let released = NIOLockedValueBox(false)

    fileprivate init(admission: InteractiveSessionAdmission) {
        self.admission = admission
    }

    func release() {
        let first = released.withLockedValue { released -> Bool in
            defer { released = true }
            return !released
        }
        if first { admission.releaseSession() }
    }
}

// MARK: - Browser frames

/// One WebSocket frame bound for a browser.
enum BrowserFrame: Sendable, Equatable {
    case binary([UInt8])
    case text(String)

    var byteCount: Int {
        switch self {
        case .binary(let bytes): bytes.count
        case .text(let text): text.utf8.count
        }
    }
}

/// Where a session's browser frames go. The WebSocket in production; tests
/// substitute a sink that can stall or fail writes on demand.
protocol BrowserFrameSink: Sendable {
    /// Queue `frame` and call `completion` once the write has finished or
    /// failed. Frames passed in order must be written in that order.
    func send(_ frame: BrowserFrame, completion: @escaping @Sendable (Result<Void, any Error>) -> Void)
}

/// Observes write completion through NIO promises: a write's promise completes
/// only when NIO has handed the bytes to the kernel, or fails when the channel
/// does. That completion is what releases a frame from the budget.
struct WebSocketFrameSink: BrowserFrameSink {
    let websocket: WebSocket

    func send(_ frame: BrowserFrame, completion: @escaping @Sendable (Result<Void, any Error>) -> Void) {
        let promise = websocket.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenComplete(completion)
        switch frame {
        case .binary(let bytes):
            websocket.send(bytes, promise: promise)
        case .text(let text):
            websocket.send(text, promise: promise)
        }
    }
}

extension WebSocket {
    /// How long a browser that stopped reading gets to finish the close
    /// handshake before its channel is torn down.
    static let stalledCloseGrace: TimeAmount = .seconds(10)

    /// Close, and guarantee the channel goes away even if the browser never
    /// reads the close frame.
    ///
    /// WebSocketKit's close waits for the peer's close frame. A browser that
    /// stopped reading never sends one, so its socket — and every write still
    /// queued on it — would stay open indefinitely. Turning on keepalive pings
    /// reuses WebSocketKit's own timeout: an unanswered ping closes the channel
    /// outright, which fails the queued writes and releases their budget.
    func closeAbandoningStalledPeer(code: WebSocketErrorCode) {
        _ = close(code: code)
        pingInterval = Self.stalledCloseGrace
    }
}

// MARK: - Per-session bounded output

/// Ordered, bounded browser output for one interactive session (STR-330).
///
/// Every frame is accounted from the moment it is handed to the socket until
/// its write completes, against both this session's budget and the replica's.
/// A frame that would exceed either, or a write that fails, ends the session:
/// dropping bytes and continuing would corrupt a terminal and desynchronize an
/// RFB stream, so overflow is a disconnect, never a gap.
///
/// Order: callers must hand frames in from one serialized context, as the
/// agent's message handler does for every session it owns. `send` passes them
/// to the sink in call order and never reorders.
final class BoundedBrowserOutput: @unchecked Sendable {
    enum Failure: Error, Sendable, Equatable {
        /// This session's queued plus in-flight output exceeded its budget.
        case sessionBudgetExceeded
        /// The replica's shared output budget is spent.
        case replicaBudgetExceeded
        /// The browser socket refused a write.
        case writeFailed(String)

        var telemetryReason: String {
            switch self {
            case .sessionBudgetExceeded: "session_budget"
            case .replicaBudgetExceeded: "replica_budget"
            case .writeFailed: "write_failed"
            }
        }

        /// What the user is told, where the stream still allows telling them.
        var userMessage: String {
            switch self {
            case .sessionBudgetExceeded, .replicaBudgetExceeded:
                "Session closed: output arrived faster than this browser could receive it"
            case .writeFailed:
                "Session closed: the connection to this browser failed"
            }
        }
    }

    private struct State {
        var accepting = true
        var bytes = 0
        var frames = 0
        var failure: Failure?
    }

    private let sink: any BrowserFrameSink
    private let admission: InteractiveSessionAdmission
    private let onFailure: @Sendable (Failure) -> Void
    private let state = NIOLockedValueBox(State())

    init(
        sink: any BrowserFrameSink,
        admission: InteractiveSessionAdmission,
        onFailure: @escaping @Sendable (Failure) -> Void
    ) {
        self.sink = sink
        self.admission = admission
        self.onFailure = onFailure
    }

    /// Queued plus in-flight output for this session.
    var outstanding: (bytes: Int, frames: Int) {
        state.withLockedValue { ($0.bytes, $0.frames) }
    }

    /// The failure that ended this output, if any.
    var failure: Failure? {
        state.withLockedValue { $0.failure }
    }

    /// Hand one frame to the browser. False means the frame was not sent and
    /// the session is over; the failure callback has run (or is a later no-op
    /// for a session already closed by its owner).
    @discardableResult
    func send(_ frame: BrowserFrame) -> Bool {
        let size = frame.byteCount
        let admitted = state.withLockedValue { state -> Result<Void, Failure>? in
            guard state.accepting else { return nil }
            let limits = admission.limits
            guard state.frames < limits.sessionFrames, size <= limits.sessionBytes - state.bytes else {
                return .failure(Self.fail(&state, .sessionBudgetExceeded))
            }
            guard admission.reserveBytes(size) else {
                return .failure(Self.fail(&state, .replicaBudgetExceeded))
            }
            state.bytes += size
            state.frames += 1
            return .success(())
        }

        switch admitted {
        case nil:
            return false
        case .failure(let failure):
            onFailure(failure)
            return false
        case .success:
            break
        }

        sink.send(frame) { [self] result in
            let failure = state.withLockedValue { state -> Failure? in
                state.bytes -= size
                state.frames -= 1
                guard case .failure(let error) = result, state.accepting else { return nil }
                return Self.fail(&state, .writeFailed(String(describing: error)))
            }
            admission.releaseBytes(size)
            if let failure { onFailure(failure) }
        }
        return true
    }

    /// Stop accepting frames because the session ended for another reason.
    /// Frames already handed to the socket keep their budget until their
    /// writes complete or fail, so a stalled socket stays accounted for until
    /// its channel is actually gone.
    func close() {
        state.withLockedValue { $0.accepting = false }
    }

    private static func fail(_ state: inout State, _ failure: Failure) -> Failure {
        state.accepting = false
        state.failure = failure
        return failure
    }
}

// MARK: - Application

extension Application {
    private struct InteractiveSessionAdmissionKey: StorageKey, LockKey {
        typealias Value = InteractiveSessionAdmission
    }

    /// The replica-wide interactive ceiling shared by console and exec.
    var interactiveSessionAdmission: InteractiveSessionAdmission {
        get {
            lazyService(InteractiveSessionAdmissionKey.self) {
                InteractiveSessionAdmission(logger: logger)
            }
        }
        set {
            storage[InteractiveSessionAdmissionKey.self] = newValue
        }
    }
}
