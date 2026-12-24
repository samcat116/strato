import Dispatch
import Foundation

#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Host-owned, read-only snapshot memory files that several jailed sandboxes
/// load at once (STR-273).
///
/// Firecracker's file-backed load maps the memory file `MAP_PRIVATE`: a page is
/// read when the guest first touches it, an unmodified page is the host's one
/// page-cache copy, and a guest write gets that guest a private page. Sandboxes
/// therefore share clean memory exactly when they load the same inode. A copy
/// or a reflink per jail is a different inode, with its own page cache.
///
/// ```
/// <jailer chroot base>/.shared-memory/
///   <scope>_<source>.mem   # root-owned, 0444, hard-linked into each jail
///   .staging-<uuid>        # a copy in progress
/// ```
///
/// - **Who shares.** The scope is the project, and part of the file's name, so
///   two projects never map the same page. Physically shared pages are a timing
///   side channel even when neither side can write them.
/// - **Who can write.** Nobody jailed. The file belongs to the agent's user and
///   has no write bit, and a jail's uid is never its owner. Callers must not
///   `chown` the path this stages: that would change the shared inode.
/// - **Lifetime.** The inode's link count is the reference count, so it survives
///   an agent restart with no record to reconcile. A base only the store still
///   links is unused, and ``removeUnused()`` drops it. Unlinking is always safe:
///   a VMM that mapped the inode keeps it.
///
/// The root sits under the jailer's chroot base because hard links cannot cross
/// filesystems.
public struct SandboxMemoryBaseStore: Sendable {
    /// What a base's bytes are, and who may map them.
    public struct Key: Sendable, Equatable {
        let fileName: String

        /// A warm-start template build. Its id is unique per build, so a rebuilt
        /// cache entry never matches a base made from the previous one.
        public static func warmTemplate(templateId: String, scope: UUID) -> Key {
            Key(source: "template-" + templateId, scope: scope)
        }

        /// A sandbox checkpoint, whose archive is immutable once captured.
        public static func snapshot(id: String, scope: UUID) -> Key {
            Key(source: snapshotSource(id), scope: scope)
        }

        static func snapshotSource(_ id: String) -> String { "snapshot-" + id.lowercased() }

        private init(source: String, scope: UUID) {
            fileName =
                scope.uuidString.lowercased() + "_" + WarmSnapshotKey.sanitize(source)
                + SandboxMemoryBaseStore.suffix
        }
    }

    public enum StoreError: Error, Sendable, Equatable, LocalizedError {
        case io(operation: String, errno: Int32)
        /// The source was replaced while it was being copied.
        case sourceChanged
        /// Bases kept disappearing or failing inspection between attempts.
        case unstable

        public var errorDescription: String? {
            switch self {
            case .io(let operation, let code): "\(operation) failed: \(String(cString: strerror(code)))"
            case .sourceChanged: "the snapshot memory changed while it was being copied"
            case .unstable: "the shared memory file kept changing"
            }
        }
    }

    static let suffix = ".mem"
    private static let stagingPrefix = ".staging-"
    private static let attempts = 3

    public let rootPath: String
    private let publications = SingleFlight<Void>()

    public init(chrootBaseDir: String) {
        rootPath = chrootBaseDir + "/.shared-memory"
    }

    /// Link the shared base for `key` at `target`, copying `source` into the
    /// store first when no base exists. Concurrent callers share one copy.
    ///
    /// `isSourceCurrent` runs after the copy and before the base becomes visible,
    /// so bytes from a replaced source are never published under this key.
    public func stage(
        _ key: Key, source: String, target: String,
        copy: @escaping @Sendable (_ from: String, _ to: String) async throws -> Void,
        isSourceCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws {
        let size = try Self.inspect(source).st_size
        let base = path(of: key)
        for _ in 0..<Self.attempts {
            if try linkBase(base, to: target, expectedSize: size) { return }
            try await publications.run(key: key.fileName) {
                try await publish(source: source, base: base, copy: copy, isSourceCurrent: isSourceCurrent)
            }
        }
        // The last publication has not been tried yet.
        guard try linkBase(base, to: target, expectedSize: size) else { throw StoreError.unstable }
    }

    /// Drop every base no jail links. Returns the names it could not remove.
    @discardableResult
    public func removeUnused() -> [String] {
        remove { name, info in name.hasSuffix(Self.suffix) && info.st_nlink == 1 }
    }

    /// Drop every scope's base of one checkpoint, because its bytes are being
    /// deleted. Running sandboxes keep what they already mapped.
    public func removeSnapshot(id: String) throws {
        let ending = "_" + WarmSnapshotKey.sanitize(Key.snapshotSource(id)) + Self.suffix
        guard remove(where: { name, _ in name.hasSuffix(ending) }).isEmpty else {
            throw StoreError.io(operation: "removing shared snapshot memory", errno: EIO)
        }
    }

    /// Drop copies a crash interrupted. Only valid while nothing is staging,
    /// i.e. before this agent life creates its first sandbox.
    @discardableResult
    public func removeAbandonedStaging() -> [String] {
        remove { name, _ in name.hasPrefix(Self.stagingPrefix) }
    }

    // MARK: - Internals

    func path(of key: Key) -> String { rootPath + "/" + key.fileName }

    /// False when there is no usable base to link.
    private func linkBase(_ base: String, to target: String, expectedSize: off_t) throws -> Bool {
        guard link(base, target) == 0 else {
            if errno == ENOENT, access(rootPath, F_OK) != 0 || access(base, F_OK) != 0 { return false }
            throw StoreError.io(operation: "linking shared memory into the jail", errno: errno)
        }
        // Judge the inode that was linked, not whatever the name means by now.
        let info = try Self.inspect(target)
        guard info.st_uid == geteuid(), info.st_mode & 0o777 == 0o444, info.st_size == expectedSize else {
            unlink(target)
            unlink(base)
            return false
        }
        return true
    }

    private func publish(
        source: String, base: String,
        copy: @Sendable (String, String) async throws -> Void, isSourceCurrent: @Sendable () -> Bool
    ) async throws {
        // Another caller's publication may have finished just before this one.
        if access(base, F_OK) == 0 { return }
        try FileManager.default.createDirectory(
            atPath: rootPath, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = rootPath + "/" + Self.stagingPrefix + UUID().uuidString.lowercased()
        defer { unlink(staging) }
        try await copy(source, staging)
        guard isSourceCurrent() else { throw StoreError.sourceChanged }
        guard chmod(staging, 0o444) == 0 else {
            throw StoreError.io(operation: "making shared memory read-only", errno: errno)
        }
        // Flushed first, so a base that survives a power loss is a whole one.
        try await Self.flush(staging)
        guard link(staging, base) == 0 || errno == EEXIST else {
            throw StoreError.io(operation: "publishing shared memory", errno: errno)
        }
    }

    private func remove(where matches: (String, stat) -> Bool) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: rootPath) else { return [] }
        return names.filter { name in
            let path = rootPath + "/" + name
            var info = stat()
            guard lstat(path, &info) == 0, matches(name, info) else { return false }
            return unlink(path) != 0 && errno != ENOENT
        }
    }

    private static func inspect(_ path: String) throws -> stat {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw StoreError.io(operation: "inspecting \(path)", errno: errno) }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw StoreError.io(operation: "inspecting \(path)", errno: EINVAL)
        }
        return info
    }

    /// On a dispatch thread, because flushing a full copy can block for seconds.
    private static func flush(_ path: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(
                    with: Result {
                        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                        guard fd >= 0 else {
                            throw StoreError.io(operation: "opening shared memory", errno: errno)
                        }
                        defer { close(fd) }
                        guard fsync(fd) == 0 else {
                            throw StoreError.io(operation: "flushing shared memory", errno: errno)
                        }
                    })
            }
        }
    }
}
