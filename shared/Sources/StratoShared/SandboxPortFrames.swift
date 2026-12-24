import Foundation

/// What a client and the control plane say to each other on the WebSocket
/// that carries one connection to a sandbox port
/// (`/api/sandboxes/{id}/ports/{port}/connect`).
///
/// Bytes travel in binary frames, everything else as JSON in text frames. The
/// control plane sends ``connected`` once the port has answered, and both
/// sides then run a ``FlowControlledStream``: neither sends more bytes than
/// the other's ``window(_:)`` frames have allowed so far.
public enum SandboxPortFrame: Equatable, Sendable {
    /// Something in the sandbox accepted the connection.
    case connected
    /// The receiver may send this many more bytes.
    case window(Int)
    /// The sender has no more bytes; the other direction goes on.
    case end
    /// The connection failed, or ended before everything was delivered.
    case error(SandboxPortFailure, message: String)

    public init(text: String) throws {
        let wire = try JSONDecoder().decode(Wire.self, from: Data(text.utf8))
        switch wire.type {
        case "connected": self = .connected
        case "window": self = .window(wire.bytes ?? 0)
        case "end": self = .end
        case "error":
            self = .error(
                wire.reason.flatMap(SandboxPortFailure.init(rawValue:)) ?? .failed,
                message: wire.message ?? "The connection to the sandbox failed")
        default:
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "Unknown frame type '\(wire.type)'"))
        }
    }

    public var text: String {
        get throws {
            let wire =
                switch self {
                case .connected: Wire(type: "connected")
                case .window(let bytes): Wire(type: "window", bytes: bytes)
                case .end: Wire(type: "end")
                case .error(let reason, let message):
                    Wire(type: "error", reason: reason.rawValue, message: message)
                }
            return String(decoding: try JSONEncoder().encode(wire), as: UTF8.self)
        }
    }

    private struct Wire: Codable {
        var type: String
        var bytes: Int?
        var reason: String?
        var message: String?
    }
}

/// Why a connection to a sandbox port could not be made or was cut off.
public enum SandboxPortFailure: String, Codable, Sendable {
    /// Nothing in the sandbox accepts connections on that port.
    case refused
    /// The sandbox or its host cannot be reached now.
    case unavailable
    /// The sandbox or its agent is too old.
    case unsupported
    case failed

    public init(_ reason: SandboxStreamCloseReason) {
        self =
            switch reason {
            case .refused: .refused
            case .unavailable: .unavailable
            case .unsupported: .unsupported
            case .finished, .failed, .cancelled, .unspecified, .UNRECOGNIZED: .failed
            }
    }
}
