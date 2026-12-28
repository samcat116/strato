import Foundation

#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Holds on to a sandbox's disk while the directory it lives in is replaced.
///
/// A sandbox whose Firecracker process is gone gets a new microVM on the disk
/// it already has. Building that microVM deletes and recreates the jail, and a
/// failure part way deletes it again, so the disk needs a second name first:
///
/// ```
/// <base>/.kept-disks/<sandbox id>/   # 0700, the agent's user
///   config.img                       # hard links to the sandbox's own files
///   rootfs.ext4                      # made last, so its presence means complete
/// ```
///
/// They are links, not copies: the disk takes no extra room, and what is kept
/// is always the sandbox's current disk. The base has to be on the sandbox's own
/// filesystem, because hard links cannot cross one.
public struct SandboxKeptDisk: Sendable {
    public enum KeptDiskError: Error, Sendable, Equatable, LocalizedError {
        /// Something other than the sandbox's own file is at the path.
        case notTheSandboxsFile(String)
        case io(operation: String, errno: Int32)

        public var errorDescription: String? {
            switch self {
            case .notTheSandboxsFile(let path): "\(path) is not a file that belongs to this sandbox"
            case .io(let operation, let code): "\(operation) failed: \(String(cString: strerror(code)))"
            }
        }
    }

    public let directory: String
    public var rootfsPath: String { directory + "/rootfs.ext4" }
    public var configPath: String { directory + "/config.img" }

    public init(baseDirectory: String, sandboxId: String) {
        directory = baseDirectory + "/.kept-disks/" + sandboxId
    }

    /// Whether a disk is kept here. False while `keep` has only got part way.
    /// Throws when that can't be told: this may be the sandbox's only disk, and
    /// taking an error for "no" would let it be deleted.
    public var isComplete: Bool {
        get throws { try Self.isFile(rootfsPath, ownedBy: nil) && Self.isFile(configPath, ownedBy: nil) }
    }

    /// Keep the sandbox's disk. Does nothing when it is kept already, which is
    /// how a rebuild that failed after deleting the jail carries on.
    ///
    /// `owner` is the jail's uid. A jailed process can put anything it likes in
    /// its jail, including a link to a file of the host, and the kept files are
    /// given to that uid again.
    public func keep(rootfs: String, config: String, owner: UInt32?) throws {
        if try isComplete { return }
        for path in [rootfs, config] where try !Self.isFile(path, ownedBy: owner) {
            throw KeptDiskError.notTheSandboxsFile(path)
        }
        try remove()
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for (source, target) in [(config, configPath), (rootfs, rootfsPath)] {
            guard link(source, target) == 0 else {
                throw KeptDiskError.io(operation: "linking \(source) to \(target)", errno: errno)
            }
        }
    }

    /// Let go of the disk. The sandbox's own files are not touched.
    public func remove() throws {
        var info = stat()
        guard lstat(directory, &info) == 0 else {
            if errno == ENOENT { return }
            throw KeptDiskError.io(operation: "inspecting \(directory)", errno: errno)
        }
        try FileManager.default.removeItem(atPath: directory)
    }

    /// Whether `path` itself, not what it points at, is a plain file of `owner`.
    /// Only a path that isn't there counts as absent; other errors are thrown.
    public static func isFile(_ path: String, ownedBy owner: UInt32?) throws -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return false }
            throw KeptDiskError.io(operation: "inspecting \(path)", errno: errno)
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return false }
        return owner.map { info.st_uid == $0 } ?? true
    }
}
