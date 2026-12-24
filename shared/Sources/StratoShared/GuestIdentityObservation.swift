import Foundation
import SwiftProtobuf

/// Whether the host hears from the identity daemon in a VM (STR-172).
public typealias GuestIdentityDaemonState = Strato_Agent_V1_GuestIdentityDaemonState
extension Strato_Agent_V1_GuestIdentityDaemonState: Codable {

    public var protocolValue: String {
        switch self {
        case .unknown: return "unknown"
        case .absent: return "absent"
        case .connected: return "connected"
        case .incompatible: return "incompatible"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "unknown": self = .unknown
        case "absent": self = .absent
        case "connected": self = .connected
        case "incompatible": self = .incompatible
        default: return nil
        }
    }

    public init(from decoder: any Swift.Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let value = Self(rawValue: try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown enum value")
        }
        self = value
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        guard !protocolValue.isEmpty else {
            throw EncodingError.invalidValue(
                self, .init(codingPath: encoder.codingPath, debugDescription: "Unknown enum value"))
        }
        var container = encoder.singleValueContainer()
        try container.encode(protocolValue)
    }
}

/// What the host knows of the identity daemon in a VM. The Codable shape is the
/// one that the control plane stores and its API returns.
public typealias GuestIdentityObservation = Strato_Agent_V1_GuestIdentityObservation
extension Strato_Agent_V1_GuestIdentityObservation: Codable {

    /// The guest chooses its version string, so only this much of it is kept.
    private static let maximumVersionLength = 64

    public init(daemon: GuestIdentityDaemonState, daemonVersion: String? = nil, checkedAt: Date) {
        self.init()
        self.daemon = daemon
        self.optionalDaemonVersion = daemonVersion.map { String($0.prefix(Self.maximumVersionLength)) }
        self.checkedAt = Google_Protobuf_Timestamp(date: checkedAt)
    }

    private enum CodingKeys: String, CodingKey { case daemon, daemonVersion, checkedAt }

    public init(from decoder: any Swift.Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            daemon: try container.decode(GuestIdentityDaemonState.self, forKey: .daemon),
            daemonVersion: try container.decodeIfPresent(String.self, forKey: .daemonVersion),
            checkedAt: try container.decode(Date.self, forKey: .checkedAt))
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try validateProtocol()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(daemon, forKey: .daemon)
        try container.encodeIfPresent(optionalDaemonVersion, forKey: .daemonVersion)
        try container.encode(checkedAt.date, forKey: .checkedAt)
    }
}
