import Foundation

#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// What setting this host up did, kept on the host.
struct HostSetupRecord: Codable, Equatable, Sendable {
    /// One step that was done.
    struct Change: Codable, Equatable, Sendable {
        let at: Date
        let id: String
        let summary: String
        /// The agent release whose list asked for it.
        let version: String
        /// Whether Strato started it, and not an operator.
        let automatic: Bool
    }

    static let path = "\(HostSetupPaths.state)/host-setup.json"
    private static let keptChanges = 20

    /// Services whose files have changed and that still run with the old ones.
    var unfinishedRestarts: [String] = []
    /// The last changes, the newest one last.
    private(set) var changes: [Change] = []

    init() {}

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        unfinishedRestarts = try container.decodeIfPresent([String].self, forKey: .unfinishedRestarts) ?? []
        changes = try container.decodeIfPresent([Change].self, forKey: .changes) ?? []
    }

    mutating func add(_ change: Change) { changes = (changes + [change]).suffix(Self.keptChanges) }

    /// A record that can't be read counts as empty: it is a log, and setting a
    /// host up must not depend on it.
    static func read(from host: HostSetupHost) -> HostSetupRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return host.text(path).flatMap { try? decoder.decode(HostSetupRecord.self, from: Data($0.utf8)) } ?? .init()
    }

    func save(to host: HostSetupHost) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try DurableFileWriter().write(try encoder.encode(self), to: host.root + Self.path, permissions: 0o644)
    }
}

/// Keeps two setups of one host apart. The kernel lets go of it when the process ends.
final class HostSetupLock: Sendable {
    private let descriptor: CInt

    /// - Returns: nil when another setup is running.
    init?(host: HostSetupHost) throws {
        let directory = host.root + HostSetupPaths.state
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let path = "\(directory)/.host-setup.lock"
        descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw DurableFileWriteError(operation: "open", path: path, errorNumber: errno)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            _ = close(descriptor)
            return nil
        }
    }

    deinit { _ = close(descriptor) }
}
