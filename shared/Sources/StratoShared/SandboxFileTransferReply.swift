import Foundation

/// What a sandbox answers on a stream that carries files (STR-314): one line of
/// JSON at the start of the bytes it sends. The guest writes it
/// (`TransferReply` in `sandbox-guest/init/src/protocol.rs`), the agent passes
/// it on unread, and the control plane reads it.
public enum SandboxFileTransferReply: Equatable, Sendable {
    /// The rest of the stream is a file, or a tar archive of a directory.
    /// `size` counts the file's bytes, or those of all files in the archive.
    /// `mode` has the permission bits of the file or directory.
    case content(isArchive: Bool, size: UInt64?, mode: UInt32)
    /// The upload is in place and made this many files, directories and links.
    case stored(entries: UInt64)
    /// Nothing was sent, or the upload stopped.
    case failed(Failure, String)

    public enum Failure: String, Sendable {
        case invalidPath = "invalid_path"
        case notFound = "not_found"
        case permissionDenied = "permission_denied"
        /// What is at the path is of the wrong kind.
        case conflict
        case invalidArchive = "invalid_archive"
        case noSpace = "no_space"
        /// The sandbox takes no transfers at the moment.
        case unavailable
        case failed
    }

    /// The longest line worth reading. The guest is untrusted, and the longest
    /// honest message names a path or two.
    public static let maxLineBytes = 16 * 1024

    private struct Wire: Codable {
        var type: String
        var format: String?
        var size: UInt64?
        var mode: UInt32?
        var entries: UInt64?
        var code: String?
        var message: String?
    }

    /// Reads the line, with or without its newline. `nil` if it is not a reply.
    public init?(line: Data) {
        guard line.count <= Self.maxLineBytes, let wire = try? JSONDecoder().decode(Wire.self, from: line) else {
            return nil
        }
        switch (wire.type, wire.format) {
        case ("content", "file"), ("content", "tar"):
            guard let mode = wire.mode else { return nil }
            self = .content(isArchive: wire.format == "tar", size: wire.size, mode: mode & 0o777)
        case ("stored", _):
            guard let entries = wire.entries else { return nil }
            self = .stored(entries: entries)
        case ("failed", _):
            self = .failed(wire.code.flatMap(Failure.init) ?? .failed, wire.message ?? "")
        default: return nil
        }
    }

    public func encodedLine() -> Data {
        var wire: Wire
        switch self {
        case .content(let isArchive, let size, let mode):
            wire = Wire(type: "content", format: isArchive ? "tar" : "file", size: size, mode: mode)
        case .stored(let entries): wire = Wire(type: "stored", entries: entries)
        case .failed(let failure, let message):
            wire = Wire(type: "failed", code: failure.rawValue, message: message)
        }
        // Strings and integers always encode.
        return try! JSONEncoder().encode(wire) + Data("\n".utf8)
    }
}
