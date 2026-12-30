import Foundation

#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Changes to a host's files that can be taken back.
extension HostSetupHost {
    /// A file as it was, with its owner.
    struct FileContents {
        let data: Data
        let permissions: Int
        let owner: [FileAttributeKey: any Sendable]
    }

    func contents(of path: String) throws -> FileContents? {
        guard exists(path) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: root + path)
        var owner: [FileAttributeKey: any Sendable] = [:]
        for key in [FileAttributeKey.ownerAccountID, .groupOwnerAccountID] {
            owner[key] = (attributes[key] as? NSNumber)?.intValue
        }
        return FileContents(
            data: try Data(contentsOf: URL(fileURLWithPath: root + path)),
            permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o600, owner: owner)
    }

    /// Writes a file in one step, so that nothing reads half of it. A file that
    /// is there keeps its owner and permissions.
    ///
    /// - Returns: What was there.
    func replaceFile(_ path: String, with data: Data, permissions: Int) throws -> FileContents? {
        let previous = try contents(of: path)
        try write(
            FileContents(data: data, permissions: previous?.permissions ?? permissions, owner: previous?.owner ?? [:]),
            to: path)
        return previous
    }

    /// Puts back what ``replaceFile(_:with:permissions:)`` returned.
    func restore(_ previous: FileContents?, at path: String) throws {
        if let previous { try write(previous, to: path) } else { deleteFile(path) }
    }

    private func write(_ file: FileContents, to path: String) throws {
        try createDirectory((path as NSString).deletingLastPathComponent, permissions: 0o755)
        try DurableFileWriter().write(file.data, to: root + path, permissions: CInt(file.permissions))
        // The umask took bits away.
        try FileManager.default.setAttributes([.posixPermissions: file.permissions], ofItemAtPath: root + path)
        if !file.owner.isEmpty { try FileManager.default.setAttributes(file.owner, ofItemAtPath: root + path) }
    }

    func createDirectory(_ path: String, permissions: Int) throws {
        guard !exists(path) else { return }
        try FileManager.default.createDirectory(
            atPath: root + (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: root + path, withIntermediateDirectories: true, attributes: [.posixPermissions: permissions])
    }

    func deleteFile(_ path: String) { try? FileManager.default.removeItem(atPath: root + path) }

    /// - Returns: Whether there was something to move, and nothing in its way.
    func move(_ source: String, to destination: String) throws -> Bool {
        guard exists(source), !exists(destination) else { return false }
        try createDirectory((destination as NSString).deletingLastPathComponent, permissions: 0o755)
        try FileManager.default.moveItem(atPath: root + source, toPath: root + destination)
        return true
    }

    /// Puts `staged`, which is on the same file system, where a program is or
    /// goes. The one that is there stays beside it with `.prev` at the end, and a
    /// process that runs it carries on.
    ///
    /// - Returns: What puts the earlier program back.
    func replaceProgram(_ path: String, with staged: String) throws -> @Sendable () async throws -> Void {
        let (program, previous) = (root + path, root + path + ".prev")
        let files = FileManager.default
        // The rename can reach the disk before the bytes it names.
        try DurableFileWriter().synchronizeFile(at: staged)
        let wasThere = files.fileExists(atPath: program)
        if wasThere {
            try? files.removeItem(atPath: previous)
            do {
                try files.linkItem(atPath: program, toPath: previous)
            } catch {
                try files.copyItem(atPath: program, toPath: previous)
            }
        }
        try Self.rename(staged, to: program)
        return {
            if wasThere {
                try Self.rename(previous, to: program)
            } else {
                try FileManager.default.removeItem(atPath: program)
            }
        }
    }

    private static func rename(_ source: String, to destination: String) throws {
        #if canImport(Glibc)
        let result = Glibc.rename(source, destination)
        #else
        let result = Darwin.rename(source, destination)
        #endif
        guard result == 0 else {
            throw DurableFileWriteError(operation: "rename", path: destination, errorNumber: errno)
        }
    }
}
