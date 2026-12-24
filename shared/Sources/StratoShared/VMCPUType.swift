import Foundation

/// The CPU a QEMU guest sees (STR-413), fixed while the guest runs.
///
/// On the wire, in the API and in the database it is one string: `host`, one
/// of the portable levels, or the name of a QEMU CPU model.
public enum VMCPUType: Sendable, Hashable {
    /// A set of CPU features that is the same on every host that offers it.
    ///
    /// QEMU has no models of these names. The agent defines each one as a QEMU
    /// model plus an explicit feature list (`PortableCPU`). A definition never
    /// changes once released, because a VM's CPU would change with it. An
    /// improved one is a new case with a new name, such as `x86-64-v3.1`.
    public enum PortableLevel: String, Sendable, CaseIterable {
        case v2 = "x86-64-v2"
        case v3 = "x86-64-v3"
        case v4 = "x86-64-v4"
    }

    /// The host's own CPU, passed through. Every VM had this before CPU types
    /// existed.
    case host
    case portable(PortableLevel)
    /// A CPU model by QEMU's name, such as `EPYC-Milan`.
    case model(String)

    public static let maximumNameLength = 64

    /// Nil for a string that cannot name a CPU type. A model name is only
    /// checked for its shape: which ones exist is each host's to say.
    public init?(rawValue: String) {
        if rawValue == "host" {
            self = .host
        } else if let level = PortableLevel(rawValue: rawValue) {
            self = .portable(level)
        } else if Self.isModelName(rawValue) {
            self = .model(rawValue)
        } else {
            return nil
        }
    }

    public var rawValue: String {
        switch self {
        case .host: return "host"
        case .portable(let level): return level.rawValue
        case .model(let name): return name
        }
    }

    /// The name goes into a libvirt document, so it is held to the characters
    /// QEMU's own names use. A misspelled level is refused here rather than
    /// reported later as a model that no host has.
    private static func isModelName(_ name: String) -> Bool {
        guard let first = name.utf8.first, name.utf8.count <= maximumNameLength,
            !name.lowercased().hasPrefix("x86-64"), name.lowercased() != "host"
        else { return false }
        func isAlphanumeric(_ byte: UInt8) -> Bool {
            (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte)
        }
        return isAlphanumeric(first)
            && name.utf8.allSatisfy { isAlphanumeric($0) || $0 == 0x2d || $0 == 0x2e || $0 == 0x5f }
    }
}

extension VMCPUType: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let value = Self(rawValue: try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a CPU type")
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
