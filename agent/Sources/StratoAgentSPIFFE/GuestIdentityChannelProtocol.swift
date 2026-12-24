import Foundation

/// The lines that open a guest identity connection, before it carries the
/// Workload API's HTTP/2 bytes.
///
/// The guest always dials the host (CID 2, ``port``), one connection per client
/// of its Workload API socket. It sends one ``Hello`` line and the host answers
/// with one ``Reply`` line. The Rust half is `identity_channel.rs` in
/// `sandbox-guest/init`, shared by the sandbox init and the VM daemon.
///
/// Neither line carries a credential, an identity or a selector: which guest is
/// calling is decided by the transport alone.
public enum GuestIdentityChannelProtocol {
    /// Separate from the control channel's 1024, which the *host* dials.
    public static let port: UInt32 = 1025
    public static let version = 1
    /// Ceiling on a hello line, including its newline.
    public static let maximumLineBytes = 1024
    /// Connections one guest may hold open, presence included.
    public static let maximumConnectionsPerGuest = 32
    /// How long a connected guest may take to send its hello.
    public static let helloTimeout: Duration = .seconds(10)

    public enum Role: String, Codable, Sendable {
        /// Carries one Workload API client connection.
        case stream
        /// Held open and silent by the VM daemon, so the host can tell a
        /// missing or outdated daemon from an issuance failure.
        case presence
    }

    public struct Hello: Codable, Equatable, Sendable {
        public let type: String
        public let protocolVersion: Int
        /// Kept as text: a role this host does not know is an unsupported
        /// version, not a malformed line.
        public let role: String
        public let forwarderVersion: String?

        enum CodingKeys: String, CodingKey {
            case type
            case protocolVersion = "protocol_version"
            case role
            case forwarderVersion = "forwarder_version"
        }

        public init(role: Role, forwarderVersion: String?, protocolVersion: Int = version) {
            self.type = "open"
            self.protocolVersion = protocolVersion
            self.role = role.rawValue
            self.forwarderVersion = forwarderVersion
        }
    }

    public enum Refusal: String, Codable, Equatable, Sendable {
        case disabled
        case unsupportedVersion = "unsupported_version"
        case notPlaced = "not_placed"
        case busy

        var message: String {
            switch self {
            case .disabled: return "workload identity is off for this guest"
            case .unsupportedVersion: return "this host speaks identity channel version \(version)"
            case .notPlaced: return "this host does not run a guest with that address"
            case .busy: return "this guest has \(maximumConnectionsPerGuest) identity connections open"
            }
        }
    }

    public enum Reply: Equatable, Sendable {
        case ready
        case refused(Refusal)

        private struct Wire: Codable {
            var type: String
            var reason: Refusal?
            var message: String?
        }

        public func encodedLine() throws -> Data {
            let wire: Wire
            switch self {
            case .ready: wire = Wire(type: "ready")
            case .refused(let refusal):
                wire = Wire(type: "refused", reason: refusal, message: refusal.message)
            }
            return try JSONEncoder().encode(wire) + Data([0x0A])
        }

        public static func decode(line: Data) throws -> Reply {
            let wire = try JSONDecoder().decode(Wire.self, from: line)
            switch (wire.type, wire.reason) {
            case ("ready", _): return .ready
            case ("refused", let reason?): return .refused(reason)
            default:
                throw DecodingError.dataCorrupted(
                    .init(codingPath: [], debugDescription: "unknown identity channel reply"))
            }
        }
    }
}
