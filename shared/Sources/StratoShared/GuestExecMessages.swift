import Foundation
import SwiftProtobuf

// MARK: - Guest Exec Messages (STR-78/STR-260; resource kind v44, session kind/state v56)
//
// Control plane ⟷ agent messages carrying an exec session inside a guest. The
// resource discriminator selects either a VM or a sandbox; the session-kind
// discriminator separates live interactive streams from recorded commands that
// survive a control-plane WebSocket reconnect while the agent process stays
// alive. The agent bridges both kinds to that guest's control protocol.
//
// Interactive frames are stream messages: correlated by `sessionId` (not
// `requestId`), ordered by the WebSocket, and never answered with
// `success`/`error`. A `guestExecStart` is answered by `guestExecStarted` on
// success or `guestExecClosed` (with a reason) on failure. Recorded reconnect
// state is instead a full level-triggered snapshot keyed by the same session.

/// A resource whose guest control channel can host an exec session.
public typealias GuestResourceKind = Strato_Agent_V1_GuestResourceKind
extension Strato_Agent_V1_GuestResourceKind {

    public var protocolValue: String {
        switch self {
        case .virtualMachine: return "virtual_machine"
        case .sandbox: return "sandbox"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "virtual_machine": self = .virtualMachine
        case "sandbox": self = .sandbox
        default: return nil
        }
    }

    public static var knownCases: [Self] { [.virtualMachine, .sandbox] }

}

/// Whether an exec session is tied to a live frontend or records a durable
/// command result for later retrieval.
public typealias GuestExecSessionKind = Strato_Agent_V1_GuestExecSessionKind
extension Strato_Agent_V1_GuestExecSessionKind {

    public var protocolValue: String {
        switch self {
        case .interactive: return "interactive"
        case .recorded: return "recorded"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "interactive": self = .interactive
        case "recorded": self = .recorded
        default: return nil
        }
    }

    public static var knownCases: [Self] { [.interactive, .recorded] }

}

/// Control plane → agent: start an exec session inside a running guest.
public typealias GuestExecStartMessage = Strato_Agent_V1_GuestExecStartMessage
extension Strato_Agent_V1_GuestExecStartMessage: WebSocketMessage {
    public var type: MessageType { .guestExecStart }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        resourceKind: GuestResourceKind,
        resourceId: String,
        sessionKind: GuestExecSessionKind,
        sessionId: String,
        command: [String],
        env: [String: String]? = nil,
        workingDir: String? = nil,
        tty: Bool = false,
        rows: Int? = nil,
        cols: Int? = nil
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonResourceKind = resourceKind
        self._jsonResourceId = resourceId
        self._jsonSessionKind = sessionKind
        self._jsonSessionId = sessionId
        self._jsonCommand = command
        self._jsonEnv = env
        self._jsonWorkingDir = workingDir
        self._jsonTty = tty
        self._jsonRows = rows
        self._jsonCols = cols
    }

}

/// The agent's current state for a recorded exec session.
public typealias GuestExecRecordedStatus = Strato_Agent_V1_GuestExecRecordedStatus
extension Strato_Agent_V1_GuestExecRecordedStatus {

    public var isTerminal: Bool {
        self != .running
    }

    public var protocolValue: String {
        switch self {
        case .running: return "running"
        case .exited: return "exited"
        case .closed: return "closed"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "running": self = .running
        case "exited": self = .exited
        case "closed": self = .closed
        default: return nil
        }
    }

    public static var knownCases: [Self] { [.running, .exited, .closed] }

}

/// Agent → control plane: the complete bounded state of a recorded exec
/// session. This is a level-triggered snapshot, not an output delta or a reply.
///
/// The agent re-offers running snapshots after registration and replays a
/// terminal snapshot until it receives ``GuestExecRecordedAckMessage``. The
/// status fields have these invariants:
///
/// - `running`: `exitCode` and `reason` are nil.
/// - `exited`: `exitCode` is non-nil and `reason` is nil.
/// - `closed`: `exitCode` is nil and `reason` is non-nil.
///
/// `revision` is a non-negative, per-session counter. The agent advances it
/// whenever the authoritative capture changes, so replicas can reject an older
/// snapshot after a reconnect without relying on socket arrival order.
///
/// `stdout` and `stderr` are authoritative raw byte snapshots. Their
/// combined size never exceeds ``outputLimitBytes``. `truncated` says
/// the capture may be incomplete: either bytes exceeded that bound or the
/// channel closed without an authoritative `exec_exit` record.
public typealias GuestExecRecordedStateMessage = Strato_Agent_V1_GuestExecRecordedStateMessage
extension Strato_Agent_V1_GuestExecRecordedStateMessage: WebSocketMessage {
    /// Maximum combined stdout and stderr bytes retained for one recorded
    /// session. Both peers use this value so the replay remains bounded.
    public static let outputLimitBytes = 1_048_576

    public var type: MessageType { .guestExecRecordedState }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sessionId: String,
        revision: Int64,
        status: GuestExecRecordedStatus,
        stdout: String,
        stderr: String,
        exitCode: Int? = nil,
        reason: String? = nil,
        truncated: Bool
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonSessionId = sessionId
        self._jsonRevision = revision
        self._jsonStatus = status
        self._jsonStdout = stdout
        self._jsonStderr = stderr
        self._jsonExitCode = exitCode
        self._jsonReason = reason
        self._jsonTruncated = truncated
    }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sessionId: String,
        revision: Int64,
        status: GuestExecRecordedStatus,
        rawStdout: Data,
        rawStderr: Data,
        exitCode: Int? = nil,
        reason: String? = nil,
        truncated: Bool
    ) {
        self.init(
            requestId: requestId,
            timestamp: timestamp,
            sessionId: sessionId,
            revision: revision,
            status: status,
            stdout: "",
            stderr: "",
            exitCode: exitCode,
            reason: reason,
            truncated: truncated
        )
        self.stdout = rawStdout
        self.stderr = rawStderr
    }

    public var rawStdout: Data? {
        hasStdout ? stdout : nil
    }

    public var rawStderr: Data? {
        hasStderr ? stderr : nil
    }

}

/// Control plane → agent: retire a terminal recorded-session snapshot after
/// the control plane durably committed or deliberately discarded its outcome.
///
/// This typed acknowledgement is keyed by `sessionId`. Its independently
/// minted `requestId` is only a log-correlation handle; it does not correlate
/// this message as a generic RPC reply. An acknowledgement is meaningful only
/// for an `exited` or `closed` snapshot.
public typealias GuestExecRecordedAckMessage = Strato_Agent_V1_GuestExecRecordedAckMessage
extension Strato_Agent_V1_GuestExecRecordedAckMessage: WebSocketMessage {
    public var type: MessageType { .guestExecRecordedAck }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sessionId: String
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonSessionId = sessionId
    }

}

/// Agent → control plane: the exec process spawned; output may follow.
public typealias GuestExecStartedMessage = Strato_Agent_V1_GuestExecStartedMessage
extension Strato_Agent_V1_GuestExecStartedMessage: WebSocketMessage {
    public var type: MessageType { .guestExecStarted }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sessionId: String
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonSessionId = sessionId
    }

}

/// Control plane → agent: stdin bytes for the exec process, and/or stdin EOF.
public typealias GuestExecInputMessage = Strato_Agent_V1_GuestExecInputMessage
extension Strato_Agent_V1_GuestExecInputMessage: WebSocketMessage {
    public var type: MessageType { .guestExecInput }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sessionId: String,
        data: String? = nil,
        eof: Bool = false
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonSessionId = sessionId
        self._jsonData = data
        self._jsonEof = eof
    }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sessionId: String,
        rawData: Data,
        eof: Bool = false
    ) {
        self.init(
            requestId: requestId, timestamp: timestamp, sessionId: sessionId,
            data: nil, eof: eof)
        self.data = rawData
    }

    public var rawData: Data? {
        hasData ? data : nil
    }

}

/// Agent → control plane: output bytes from the exec process.
public typealias GuestExecOutputMessage = Strato_Agent_V1_GuestExecOutputMessage
extension Strato_Agent_V1_GuestExecOutputMessage: WebSocketMessage {
    public var type: MessageType { .guestExecOutput }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sessionId: String,
        stream: String,
        data: String
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonSessionId = sessionId
        self._jsonStream = stream
        self._jsonData = data
    }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sessionId: String,
        stream: String,
        rawData: Data
    ) {
        self.init(
            requestId: requestId, timestamp: timestamp, sessionId: sessionId, stream: stream,
            data: "")
        self.data = rawData
    }

    public var rawData: Data? {
        hasData ? data : nil
    }

}

/// Control plane → agent: resize the exec session's PTY.
public typealias GuestExecResizeMessage = Strato_Agent_V1_GuestExecResizeMessage
extension Strato_Agent_V1_GuestExecResizeMessage: WebSocketMessage {
    public var type: MessageType { .guestExecResize }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sessionId: String,
        rows: Int,
        cols: Int
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonSessionId = sessionId
        self._jsonRows = rows
        self._jsonCols = cols
    }

}

/// Agent → control plane: the exec process ended. Terminal for the session;
/// all output was sent before this message.
public typealias GuestExecExitMessage = Strato_Agent_V1_GuestExecExitMessage
extension Strato_Agent_V1_GuestExecExitMessage: WebSocketMessage {
    public var type: MessageType { .guestExecExit }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sessionId: String,
        exitCode: Int
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonSessionId = sessionId
        self._jsonExitCode = exitCode
    }

}

/// Control plane → agent: tear down an exec session (the browser went away).
public typealias GuestExecCloseMessage = Strato_Agent_V1_GuestExecCloseMessage
extension Strato_Agent_V1_GuestExecCloseMessage: WebSocketMessage {
    public var type: MessageType { .guestExecClose }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sessionId: String,
        reason: String? = nil
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonSessionId = sessionId
        self._jsonReason = reason
    }

}

/// Agent → control plane: the exec session ended without an exit code — the
/// spawn failed, the guest channel died, or the resource stopped. Terminal for
/// the session.
public typealias GuestExecClosedMessage = Strato_Agent_V1_GuestExecClosedMessage
extension Strato_Agent_V1_GuestExecClosedMessage: WebSocketMessage {
    public var type: MessageType { .guestExecClosed }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sessionId: String,
        reason: String? = nil
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonSessionId = sessionId
        self._jsonReason = reason
    }

}

// MARK: - Sandbox Workload Logs

/// Agent → control plane: one line of the sandbox workload's stdout/stderr,
/// destined for Loki (the sandbox counterpart of `VMLogMessage`).
public typealias SandboxLogMessage = Strato_Agent_V1_SandboxLogMessage
extension Strato_Agent_V1_SandboxLogMessage: WebSocketMessage {
    public var type: MessageType { .sandboxLog }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        sandboxId: String,
        stream: String,
        message: String
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonSandboxId = sandboxId
        self._jsonStream = stream
        self._jsonMessage = message
    }

}
