import Foundation
import SwiftProtobuf

// MARK: - Sandbox stream messages (STR-318)
//
// Control plane ⟷ agent messages carrying a stream of raw bytes to something
// inside a running sandbox. They are correlated by `sessionID` and ordered by
// the WebSocket. ``FlowControlledStream`` is the flow control both ends run.

public enum SandboxStreamLimits {
    /// Unread bytes each side allows the other to send.
    public static let window = 256 * 1024
    /// Most bytes in one message.
    public static let maxDataBytes = 32 * 1024
}

/// Control plane → agent: open a stream to something inside a running sandbox.
public typealias SandboxStreamOpenMessage = Strato_Agent_V1_SandboxStreamOpenMessage
public typealias SandboxStreamTarget = Strato_Agent_V1_SandboxStreamTarget
extension Strato_Agent_V1_SandboxStreamOpenMessage: WebSocketMessage {
    public var type: MessageType { .sandboxStreamOpen }

    public init(sessionID: String, sandboxID: String, target: SandboxStreamTarget, window: Int) {
        self.init()
        self.requestID = UUID().uuidString
        self.timestamp = Google_Protobuf_Timestamp(date: Date())
        self.sessionID = sessionID
        self.sandboxID = sandboxID
        self.target = target
        self.window = UInt32(window)
    }
}

extension Strato_Agent_V1_SandboxStreamTarget {
    /// A TCP server listening on the sandbox's loopback interface.
    public static func port(_ port: UInt16) -> Self {
        var target = Self()
        target.port.port = UInt32(port)
        return target
    }

    /// Files to store at `path`: the contents of one file, or an archive to
    /// unpack into a directory. See ``SandboxFileTransferReply``.
    public static func writeFiles(path: String, archive: Bool, mode: UInt32? = nil) -> Self {
        var target = Self()
        target.writeFiles.path = path
        target.writeFiles.archive = archive
        target.writeFiles.optionalMode = mode
        return target
    }

    /// The file at `path`, or an archive of the directory there.
    public static func readFiles(path: String) -> Self {
        var target = Self()
        target.readFiles.path = path
        return target
    }

    /// What an agent must have agreed to before it can be sent this target.
    public var requiredCapabilities: [String] {
        switch kind {
        case .port, nil: [AgentProtocolCompatibility.sandboxStreams]
        case .writeFiles, .readFiles:
            [AgentProtocolCompatibility.sandboxStreams, AgentProtocolCompatibility.sandboxFiles]
        }
    }
}

/// Agent → control plane: the stream is connected to its target.
public typealias SandboxStreamOpenedMessage = Strato_Agent_V1_SandboxStreamOpenedMessage
extension Strato_Agent_V1_SandboxStreamOpenedMessage: WebSocketMessage {
    public var type: MessageType { .sandboxStreamOpened }

    public init(sessionID: String, window: Int) {
        self.init()
        self.requestID = UUID().uuidString
        self.timestamp = Google_Protobuf_Timestamp(date: Date())
        self.sessionID = sessionID
        self.window = UInt32(window)
    }
}

/// Both directions: the next bytes of the stream.
public typealias SandboxStreamDataMessage = Strato_Agent_V1_SandboxStreamDataMessage
extension Strato_Agent_V1_SandboxStreamDataMessage: WebSocketMessage {
    public var type: MessageType { .sandboxStreamData }

    public init(sessionID: String, data: Data, end: Bool = false) {
        self.init()
        self.requestID = UUID().uuidString
        self.timestamp = Google_Protobuf_Timestamp(date: Date())
        self.sessionID = sessionID
        self.data = data
        self.end = end
    }
}

/// Both directions: the sender of data may send as many more bytes.
public typealias SandboxStreamWindowMessage = Strato_Agent_V1_SandboxStreamWindowMessage
extension Strato_Agent_V1_SandboxStreamWindowMessage: WebSocketMessage {
    public var type: MessageType { .sandboxStreamWindow }

    public init(sessionID: String, bytes: Int) {
        self.init()
        self.requestID = UUID().uuidString
        self.timestamp = Google_Protobuf_Timestamp(date: Date())
        self.sessionID = sessionID
        self.bytes = UInt32(bytes)
    }
}

/// Both directions: the stream is over.
public typealias SandboxStreamCloseMessage = Strato_Agent_V1_SandboxStreamCloseMessage
public typealias SandboxStreamCloseReason = Strato_Agent_V1_SandboxStreamCloseReason
extension Strato_Agent_V1_SandboxStreamCloseMessage: WebSocketMessage {
    public var type: MessageType { .sandboxStreamClose }

    public init(sessionID: String, reason: SandboxStreamCloseReason, detail: String? = nil) {
        self.init()
        self.requestID = UUID().uuidString
        self.timestamp = Google_Protobuf_Timestamp(date: Date())
        self.sessionID = sessionID
        self.reason = reason
        self.optionalDetail = detail
    }
}

/// Why a sandbox stream ended before everything on it was delivered.
public struct SandboxStreamError: Error, Equatable, LocalizedError, Sendable {
    public let reason: SandboxStreamCloseReason
    public let detail: String?

    public init(_ reason: SandboxStreamCloseReason, _ detail: String? = nil) {
        self.reason = reason
        self.detail = detail
    }

    public var errorDescription: String? {
        if let detail { return detail }
        return switch reason {
        case .refused: "The sandbox refused the connection"
        case .unavailable: "The sandbox is not running"
        case .unsupported: "The sandbox does not support this"
        case .cancelled: "The connection was cancelled"
        case .finished, .failed, .unspecified, .UNRECOGNIZED: "The connection to the sandbox failed"
        }
    }
}
