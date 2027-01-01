import Crypto
import Foundation
import StratoShared

#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Integrity and local durability evidence, NOT proof that Firecracker can load
/// the checkpoint. STR-312 must obtain that separate proof before destruction.
/// The runtime owns the archive and excludes writers while publishing/verifying.
public struct SandboxCheckpointManifest: Codable, Sendable, Equatable {
    public static let filename = "checkpoint-integrity.json"
    /// Version 1 has each file's plain SHA-256, version 2 its
    /// `SparseFileDigest`. Both can be verified.
    static let currentVersion = 2
    static let supportedVersions = 1...currentVersion
    public let version: Int
    public let sandboxId: String
    public let snapshotId: String
    public let identityNonce: String
    public let firecrackerVersion: String
    public let guestControlProtocolVersion: Int
    public let artifacts: [Artifact]

    /// Structural checks only. Call verifyIfPresent to hash the actual files;
    /// this value alone is never a restorable or reclamation proof.
    public var hasValidShape: Bool {
        Self.supportedVersions.contains(version) && UUID(uuidString: sandboxId) != nil
            && UUID(uuidString: snapshotId) != nil
            && !identityNonce.isEmpty && !firecrackerVersion.isEmpty && guestControlProtocolVersion > 0
            && artifacts.count == SandboxSnapshotArtifactKind.knownCases.count
            && Set(artifacts.map(\.kind)) == Set(SandboxSnapshotArtifactKind.knownCases)
            && artifacts.allSatisfy {
                $0.sizeBytes > 0 && $0.sha256.utf8.count == 64
                    && $0.sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            }
    }

    public struct Artifact: Codable, Sendable, Equatable {
        public let kind: SandboxSnapshotArtifactKind
        public let sizeBytes: Int64
        public let sha256: String
        /// What the file occupied when it was captured, which is less than its
        /// size when it is sparse. Nil in version 1.
        public var occupiedBytes: Int64? = nil

        func hasSameContent(as other: Artifact) -> Bool {
            kind == other.kind && sizeBytes == other.sizeBytes && sha256 == other.sha256
        }
    }

    /// The storage all artifacts take, `Int64.max` when that can't be counted.
    public var storageBytes: Int64 {
        artifacts.reduce(0) { partial, artifact in
            let bytes = artifact.occupiedBytes ?? artifact.sizeBytes
            let (sum, overflow) = partial.addingReportingOverflow(bytes)
            return overflow || bytes < 0 ? Int64.max : sum
        }
    }

    public enum CheckpointError: Error, LocalizedError, Sendable, Equatable {
        case invalidManifest
        case invalidArtifact
        case identityMismatch
        case integrityMismatch
        /// An `errno`, with the saved file it is about when only one is.
        case ioFailure(Int32, file: String? = nil)

        public var errorDescription: String? {
            switch self {
            case .invalidManifest:
                "The sandbox's saved state has an unreadable or missing integrity record"
            case .invalidArtifact:
                "The sandbox's saved state has a file that is empty or not a plain file"
            case .identityMismatch:
                "The saved state belongs to a different sandbox or checkpoint"
            case .integrityMismatch:
                "The sandbox's saved state is damaged: its files changed after they were saved"
            case .ioFailure(ENOENT, .some(let file)):
                "The sandbox's saved state is incomplete: \(file) is missing"
            case .ioFailure(let code, let file):
                "Could not access \(file ?? "the sandbox's saved state"): \(String(cString: strerror(code)))"
            }
        }
    }

    /// The Firecracker that took the snapshot in `directory`, if that was written
    /// down. Not verified: it only says which one to try.
    public static func firecrackerVersion(inArchive directory: String) -> String? {
        struct Recorded: Decodable { let firecrackerVersion: String }
        return (try? Data(contentsOf: URL(fileURLWithPath: directory + "/" + filename)))
            .flatMap { try? JSONDecoder().decode(Recorded.self, from: $0) }?.firecrackerVersion
    }

    /// Flush each pinned regular artifact, hash its bytes, then publish and
    /// flush the manifest and archive directory. A failure never authorizes
    /// teardown. No paths or names from JSON are used to access the filesystem.
    public static func publish(
        directory: String, sandboxId: String, snapshotId: String,
        identityNonce: String, firecrackerVersion: String,
        guestControlProtocolVersion: Int
    ) throws -> Self {
        guard UUID(uuidString: sandboxId) != nil, UUID(uuidString: snapshotId) != nil,
            !identityNonce.isEmpty, !firecrackerVersion.isEmpty,
            guestControlProtocolVersion > 0
        else { throw CheckpointError.invalidManifest }
        let archive = try openDirectory(directory)
        defer { _ = close(archive) }
        let artifacts = try SandboxSnapshotArtifactKind.knownCases.map {
            try inspect(kind: $0, archive: archive, version: currentVersion, flush: true)
        }
        let manifest = Self(
            version: currentVersion, sandboxId: sandboxId, snapshotId: snapshotId,
            identityNonce: identityNonce, firecrackerVersion: firecrackerVersion,
            guestControlProtocolVersion: guestControlProtocolVersion, artifacts: artifacts)
        let data = try JSONEncoder().encode(manifest)
        let temporary = ".checkpoint-integrity-\(UUID().uuidString)"
        let fd = openat(archive, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw CheckpointError.ioFailure(errno) }
        defer {
            _ = close(fd)
            _ = unlinkat(archive, temporary, 0)
        }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw CheckpointError.ioFailure(errno) }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw CheckpointError.ioFailure(errno) }
        guard renameat(archive, temporary, archive, filename) == 0 else {
            throw CheckpointError.ioFailure(errno)
        }
        guard fsync(archive) == 0 else { throw CheckpointError.ioFailure(errno) }
        // Capture creates both snapshots/<id> and, on first use, snapshots.
        // Flush the sandbox directory too, so that new parent entry survives.
        var parentPath = directory
        for _ in 0..<2 {
            parentPath = (parentPath as NSString).deletingLastPathComponent
            let parent = try openDirectory(parentPath)
            let result = fsync(parent)
            let failure = errno
            _ = close(parent)
            guard result == 0 else { throw CheckpointError.ioFailure(failure) }
        }
        return manifest
    }

    /// Nil is a legacy archive without local evidence. A present but invalid
    /// sidecar always fails closed; it cannot downgrade to the legacy path.
    public static func verifyIfPresent(
        directory: String, sandboxId: String, snapshotId: String, identityNonce: String
    ) throws -> Self? {
        let archive = try openDirectory(directory)
        defer { _ = close(archive) }
        let fd = openat(archive, filename, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw CheckpointError.ioFailure(errno) }
        defer { _ = close(fd) }
        let metadata = try regularFile(fd)
        guard metadata.st_size > 0, metadata.st_size <= 65_536 else {
            throw CheckpointError.invalidManifest
        }
        let manifest = try JSONDecoder().decode(Self.self, from: readAll(fd, limit: 65_536))
        guard manifest.hasValidShape else { throw CheckpointError.invalidManifest }
        guard manifest.sandboxId == sandboxId, manifest.snapshotId == snapshotId,
            manifest.identityNonce == identityNonce
        else { throw CheckpointError.identityMismatch }
        for expected in manifest.artifacts {
            let actual = try inspect(
                kind: expected.kind, archive: archive, version: manifest.version, flush: false)
            guard expected.hasSameContent(as: actual) else { throw CheckpointError.integrityMismatch }
        }
        return manifest
    }

    private static func openDirectory(_ directory: String) throws -> Int32 {
        let fd = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw CheckpointError.ioFailure(errno) }
        return fd
    }

    private static func regularFile(_ fd: Int32) throws -> stat {
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw CheckpointError.ioFailure(errno) }
        guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), metadata.st_nlink == 1 else {
            throw CheckpointError.invalidArtifact
        }
        return metadata
    }

    private static func inspect(
        kind: SandboxSnapshotArtifactKind, archive: Int32, version: Int, flush: Bool
    ) throws -> Artifact {
        let fd = openat(archive, kind.filename, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CheckpointError.ioFailure(errno, file: kind.filename) }
        defer { _ = close(fd) }
        let before = try regularFile(fd)
        guard before.st_size > 0 else { throw CheckpointError.invalidArtifact }
        if flush, fsync(fd) != 0 { throw CheckpointError.ioFailure(errno) }
        let sha256 =
            version == 1 ? try plainSHA256(fd, size: before.st_size) : try sparseSHA256(fd, size: before.st_size)
        let after = try regularFile(fd)
        guard after.st_size == before.st_size else { throw CheckpointError.integrityMismatch }
        // A filesystem may set aside more than the file's size.
        let occupied = min(Int64(after.st_blocks) * 512, Int64(after.st_size))
        return Artifact(
            kind: kind, sizeBytes: Int64(after.st_size), sha256: sha256,
            occupiedBytes: version == 1 ? nil : occupied)
    }

    private static func sparseSHA256(_ fd: Int32, size: off_t) throws -> String {
        do {
            return try SparseFileDigest.sha256Hex(descriptor: fd, sizeBytes: Int64(size))
        } catch SparseFileDigest.DigestError.io(let code) {
            throw CheckpointError.ioFailure(code)
        } catch SparseFileDigest.DigestError.truncated {
            throw CheckpointError.integrityMismatch
        }
    }

    private static func plainSHA256(_ fd: Int32, size: off_t) throws -> String {
        var hash = SHA256()
        var total: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1_048_576)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw CheckpointError.ioFailure(errno) }
            if count == 0 { break }
            total += Int64(count)
            guard total <= size else { throw CheckpointError.integrityMismatch }
            hash.update(data: Data(buffer.prefix(count)))
        }
        guard total == size else { throw CheckpointError.integrityMismatch }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func readAll(_ fd: Int32, limit: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw CheckpointError.ioFailure(errno) }
            if count == 0 { return data }
            guard count <= limit - data.count else { throw CheckpointError.invalidManifest }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}
