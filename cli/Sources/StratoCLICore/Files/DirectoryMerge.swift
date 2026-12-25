import Foundation

/// Moves an unpacked archive into a directory that may already have contents.
///
/// `tar` can't do that safely with an archive from a sandbox: it may follow
/// links that are already there, and an earlier copy may have brought those.
/// Here, no link below the destination is followed.
struct DirectoryMerge {
    private let moves: [(from: String, to: String)]

    /// Finds out what has to move. Throws, before anything has changed, if
    /// something is in the way.
    init(from source: String, into destination: String) throws {
        var moves: [(from: String, to: String)] = []
        var pending = [(source, destination)]
        while let (from, to) = pending.popLast() {
            // Its contents move to a directory that exists, whose mode stays.
            _ = Self.makeWritable(from)
            let earlierMoves = moves.count
            for name in try FileManager.default.contentsOfDirectory(atPath: from).sorted() {
                let (new, old) = (from + "/" + name, to + "/" + name)
                switch (Self.type(new), Self.type(old)) {
                case (_, nil): moves.append((new, old))
                case (.typeDirectory, .typeDirectory): pending.append((new, old))
                case (.typeDirectory, .typeSymbolicLink):
                    throw CLIError.config(
                        "'\(old)' is a link here and a directory in the sandbox. Links are not followed, "
                            + "so remove it or choose another destination. Nothing was changed.")
                case (.typeDirectory, _), (_, .typeDirectory):
                    throw CLIError.config(
                        "'\(old)' is a directory on only one side. Remove it or choose another destination. "
                            + "Nothing was changed.")
                default: moves.append((new, old))
                }
            }
            // Its owner may have protected it on purpose, so its mode is left alone.
            guard moves.count == earlierMoves || access(to, W_OK | X_OK) == 0 else {
                throw CLIError.config(
                    "'\(to)' is write-protected. Make it writable or choose another destination. "
                        + "Nothing was changed.")
            }
        }
        self.moves = moves
    }

    func run() throws {
        for move in moves {
            // Moving a directory changes its `..`, which takes write permission.
            let mode = Self.type(move.from) == .typeDirectory ? Self.makeWritable(move.from) : nil
            // Replaces a link instead of what it points to.
            if rename(move.from, move.to) != 0 {
                guard errno == EXDEV else { throw Self.failure(move.to) }
                try Self.copy(move.from, to: move.to)
            }
            if let mode { chmod(move.to, mode) }
        }
    }

    /// For a source that may be on another disk. The copy is made in a private
    /// directory beside the target and then renamed, so nobody sees half of it or
    /// can read it before it has its mode. Hard links to files outside `source`
    /// become files of their own.
    static func copy(_ source: String, to target: String, mode: Int? = nil) throws {
        let files = FileManager.default
        let nearby = URL(fileURLWithPath: target).deletingLastPathComponent().path + "/.strato-\(UUID().uuidString)"
        try files.createDirectory(
            atPath: nearby, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { remove(nearby) }
        let copy = nearby + "/copy"
        try files.copyItem(atPath: source, toPath: copy)
        if let mode { try files.setAttributes([.posixPermissions: mode], ofItemAtPath: copy) }
        guard rename(copy, target) == 0 else { throw failure(target) }
    }

    private static func failure(_ path: String) -> CLIError {
        .config("Could not write '\(path)': \(String(cString: strerror(errno))).")
    }

    /// Removes a directory, even if it has parts that are write-protected.
    static func remove(_ directory: String) {
        var pending = [directory]
        while let next = pending.popLast() {
            _ = makeWritable(next)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: next)) ?? []
            pending += names.map { next + "/" + $0 }.filter { type($0) == .typeDirectory }
        }
        try? FileManager.default.removeItem(atPath: directory)
    }

    /// Returns the old mode if it had to change.
    private static func makeWritable(_ directory: String) -> mode_t? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: directory)
        guard let mode = (attributes?[.posixPermissions] as? NSNumber)?.uint16Value, mode & 0o700 != 0o700 else {
            return nil
        }
        chmod(directory, mode_t(mode) | 0o700)
        return mode_t(mode)
    }

    /// Doesn't follow links.
    private static func type(_ path: String) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
    }
}
