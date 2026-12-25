import Foundation

/// What `strato sandbox cp` did, and its `-o json`.
public struct SandboxCopyResult: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case file, directory
    }

    public let source: String
    public let destination: String
    public let type: Kind
    /// Bytes sent or received. For a directory, the size of its archive.
    public let sizeBytes: Int
}

/// Copies a file or a directory between this machine and a sandbox.
///
/// Directories travel as tar archives, made and unpacked by the system's `tar`.
/// They pass through a temporary file, so that a transfer can be repeated while
/// a sandbox wakes up, and a broken download changes nothing here.
public struct SandboxCopy: Sendable {
    private let client: SandboxFileClient

    public init(client: SandboxFileClient) {
        self.client = client
    }

    public func upload(_ source: String, to destination: String) async throws -> SandboxCopyResult {
        let destination = SandboxCopyEndpoint.destination(destination, for: source)
        // Follows links, as `cp` does for what it is given by name.
        let resolved = URL(fileURLWithPath: source).resolvingSymlinksInPath()
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolved.path) else {
            throw CLIError.config("There is no file or directory at '\(source)', or it can't be read.")
        }
        switch attributes[.type] as? FileAttributeType {
        case .typeRegular:
            let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
            try await client.upload(resolved, isArchive: false, mode: mode & 0o777, to: destination)
            return try result(source, destination, .file, transferred: resolved)
        case .typeDirectory:
            let archive = Self.temporaryFile()
            defer { try? FileManager.default.removeItem(at: archive) }
            // Others can read the directory for temporary files.
            try await Self.tar(["-cf", archive.path, "-C", resolved.path, "."], umask: "077")
            try await client.upload(archive, isArchive: true, to: destination)
            return try result(source, destination, .directory, transferred: archive)
        default:
            throw CLIError.config("'\(source)' is neither a file nor a directory.")
        }
    }

    public func download(_ source: String, to destination: String) async throws -> SandboxCopyResult {
        let download = try await client.download(source)
        defer { try? FileManager.default.removeItem(at: download.file) }

        let given = destination
        var destination = SandboxCopyEndpoint.destination(destination, for: source)
        let files = FileManager.default
        if download.isArchive {
            let isNew = !files.fileExists(atPath: destination)
            try files.createDirectory(atPath: destination, withIntermediateDirectories: true)
            // Usually on the same disk as everything below the destination, so
            // that moving is a rename.
            let unpacked = destination + "/.strato-\(UUID().uuidString)"
            try files.createDirectory(
                atPath: unpacked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { DirectoryMerge.remove(unpacked) }
            // Never writable by others, whatever the sandbox says.
            try await Self.tar(
                ["-xf", download.file.path, "--no-same-owner", "--no-same-permissions", "-C", unpacked],
                umask: "go-w")
            let merge = try DirectoryMerge(from: unpacked, into: destination)
            if isNew {
                // The archive has no entry for the directory itself. It must not
                // be open to more people here, before there is anything in it.
                let mode = try files.attributesOfItem(atPath: destination)[.posixPermissions] as? NSNumber
                try files.setAttributes(
                    [.posixPermissions: (mode?.intValue ?? 0o755) & download.mode & 0o755 | 0o700],
                    ofItemAtPath: destination)
            }
            try merge.run()
            return try result(source, destination, .directory, transferred: download.file)
        }

        if Self.isDirectory(destination) {
            destination = SandboxCopyEndpoint.destination(destination + "/", for: source)
            guard !Self.isDirectory(destination) else {
                throw CLIError.config("'\(destination)' is a directory, and '\(source)' is a file.")
            }
        }
        // Follows a link that was given by name, but not one that happens to have
        // the name of the source: an earlier copy may have brought it.
        var target = URL(fileURLWithPath: destination)
        if destination == given { target = target.resolvingSymlinksInPath() }
        let directory = target.deletingLastPathComponent()
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        // The temporary file may be on another disk. Copying to a neighbor first
        // makes the last step a rename, so nobody sees half a file.
        let neighbor = directory.appendingPathComponent(".strato-\(UUID().uuidString)")
        defer { try? files.removeItem(at: neighbor) }
        try files.copyItem(at: download.file, to: neighbor)
        // Never writable by others, whatever the sandbox says.
        try files.setAttributes([.posixPermissions: download.mode & 0o755], ofItemAtPath: neighbor.path)
        guard rename(neighbor.path, target.path) == 0 else {
            throw CLIError.config("Could not write '\(destination)': \(String(cString: strerror(errno))).")
        }
        return try result(source, destination, .file, transferred: download.file)
    }

    private func result(
        _ source: String, _ destination: String, _ type: SandboxCopyResult.Kind, transferred file: URL
    ) throws -> SandboxCopyResult {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return SandboxCopyResult(
            source: source, destination: destination, type: type,
            sizeBytes: (attributes[.size] as? NSNumber)?.intValue ?? 0)
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("strato-\(UUID().uuidString).tar")
    }

    /// GNU tar and bsdtar both keep an archive's own links from leading outside,
    /// but only bsdtar checks the links that are there already. So archives are
    /// unpacked into an empty directory.
    private static func tar(_ arguments: [String], umask: String) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", #"umask "$0" && exec tar "$@""#, umask] + arguments
        // Otherwise macOS adds a `._` file for every file with attributes.
        process.environment = ProcessInfo.processInfo.environment.merging(["COPYFILE_DISABLE": "1"]) { $1 }
        // Standard output may be carrying JSON.
        process.standardOutput = FileHandle.standardError
        let status = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else {
            throw CLIError.config("'tar' failed with status \(status). See its message above.")
        }
    }
}
