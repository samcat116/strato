import Foundation
import StratoShared

// MARK: - Image Source

/// Provides a local file for an image referenced by `ImageInfo` (downloading
/// and caching as needed). Implemented by the agent's `ImageCacheService`;
/// abstracted here so the storage layer stays testable without networking.
public protocol ImageSource: Sendable {
    /// Returns a local filesystem path holding the bytes of a specific typed
    /// artifact (kernel, rootfs, ...), downloading it first if not cached.
    func localImagePath(for imageInfo: ImageInfo, kind: ArtifactKind) async throws -> String
}

// MARK: - Volume Info

/// Result of querying a volume's on-disk state.
public struct VolumeInfoResult: Codable, Sendable {
    public let actualSize: Int64
    public let virtualSize: Int64
    public let format: String
    public let dirty: Bool
    public let encrypted: Bool

    public init(actualSize: Int64, virtualSize: Int64, format: String, dirty: Bool, encrypted: Bool) {
        self.actualSize = actualSize
        self.virtualSize = virtualSize
        self.format = format
        self.dirty = dirty
        self.encrypted = encrypted
    }
}

/// Storage-side facts needed before QEMU may opt into discard or direct I/O.
///
/// Reasons are operator-facing and deliberately travel separately from the
/// booleans: a failed probe is a safe, supported fallback rather than a volume
/// convergence failure, but it still needs to be diagnosable.
public struct StorageBlockDeviceCapabilities: Equatable, Sendable {
    public let discardSupported: Bool
    public let discardUnavailableReason: String?
    public let directIOSupported: Bool
    public let directIOUnavailableReason: String?

    public init(
        discardSupported: Bool,
        discardUnavailableReason: String? = nil,
        directIOSupported: Bool,
        directIOUnavailableReason: String? = nil
    ) {
        self.discardSupported = discardSupported
        self.discardUnavailableReason = discardUnavailableReason
        self.directIOSupported = directIOSupported
        self.directIOUnavailableReason = directIOUnavailableReason
    }

    public static let unsupported = Self(
        discardSupported: false,
        discardUnavailableReason: "the storage backend did not advertise safe deallocation",
        directIOSupported: false,
        directIOUnavailableReason: "the storage backend did not advertise direct I/O")
}

public struct SnapshotExportResult: Equatable, Sendable {
    public let partCount: Int
    /// Whether the files hold only the difference to the base snapshot.
    public let incremental: Bool

    public init(partCount: Int, incremental: Bool) {
        self.partCount = partCount
        self.incremental = incremental
    }
}

/// An exported snapshot, as a backend that builds a volume from it sees it.
public struct ExportedSnapshotSource: Sendable {
    /// The size of the volume when the snapshot was taken.
    public let volumeSizeBytes: Int64
    /// The size of all files together. Later ones can overwrite earlier ones.
    public let storedBytes: Int64
    /// Only one file at a time is on the host.
    public let largestPartBytes: Int64
    public let partCount: Int
    /// Puts one file, already verified, at the given path.
    public let fetch: @Sendable (_ number: Int, _ path: String) async throws -> Void

    public init(
        volumeSizeBytes: Int64, partSizes: [Int64],
        fetch: @escaping @Sendable (_ number: Int, _ path: String) async throws -> Void
    ) {
        self.volumeSizeBytes = volumeSizeBytes
        storedBytes = partSizes.reduce(0, +)
        largestPartBytes = partSizes.max() ?? 0
        partCount = partSizes.count
        self.fetch = fetch
    }

    /// The most space that a host needs while it writes the volume to a raw
    /// file, and then converts that file unless the volume is raw itself.
    public func peakBytes(converting: Bool) -> Int64 {
        let data = min(storedBytes, volumeSizeBytes)
        return max(data + largestPartBytes, converting ? data * 2 : 0)
    }
}

// MARK: - Storage Backend Protocol

/// Storage driver interface: everything that turns images and empty space into
/// attachable disks. The counterpart of `HypervisorService` (compute) and
/// `NetworkServiceProtocol` (networking).
///
/// The backend owns volume placement: callers pass IDs, the backend decides
/// its attachment and reports it through `DiskAttachment` (the control plane
/// stores whatever the agent reports and never derives storage layout itself).
/// Operations that hand back a disk return a typed `DiskAttachment` so
/// hypervisor drivers never guess at formats.
///
/// The first implementation is `FileSystemStorageBackend` (qemu-img on a local
/// directory). Future backends (LVM, Ceph RBD, ZFS) can implement
/// `createVolumeFromImage`/`cloneVolume` efficiently (backing files, reflinks,
/// COW snapshots) instead of full copies.
public protocol StorageBackend: Actor {
    /// Creates a new empty volume of `sizeBytes` and returns its attachment.
    func createVolume(volumeId: String, sizeBytes: Int64, format: DiskFormat) async throws -> DiskAttachment

    /// Creates a volume whose content comes from an image, converting between
    /// formats when the source image's format differs from `format`.
    func createVolumeFromImage(
        volumeId: String, imageInfo: ImageInfo, format: DiskFormat, artifactKind: ArtifactKind
    ) async throws
        -> DiskAttachment

    /// Adopts bytes that predate managed-volume host layout. The supplied path
    /// is accepted only together with a control-plane-issued volume identity;
    /// implementations must preserve the existing bytes and make that identity
    /// visible through `listVolumes()` before returning.
    func adoptVolume(
        volumeId: String, existingPath: String, format: DiskFormat
    ) async throws -> DiskAttachment

    /// Deletes a volume and everything under its directory (idempotent).
    func deleteVolume(volumeId: String) async throws

    /// Durably prevents a materialized volume rejected by admission from being
    /// returned by `listVolumes()`, then attempts to remove its bytes.
    ///
    /// If physical deletion cannot finish, the backend must retain enough
    /// durable state to keep the artifact out of inventory after a restart and
    /// retry cleanup before it can report an authoritative inventory again.
    func rejectVolume(volumeId: String) async throws

    /// Grows a volume to `newSizeBytes` (must be detached).
    ///
    /// The attachment is the backend-owned identity. Network backends do not
    /// have a host path, and callers must not manufacture one merely to fit a
    /// filesystem-shaped interface.
    func resizeVolume(attachment: DiskAttachment, newSizeBytes: Int64) async throws

    /// Creates a point-in-time snapshot of a volume; returns the snapshot's path.
    ///
    /// The snapshot must keep its capture-time bytes for its whole lifetime,
    /// whatever is later written to the volume (STR-375).
    func createSnapshot(
        volumeId: String, snapshotId: String, attachment: DiskAttachment
    ) async throws -> String

    /// Deletes a snapshot, deriving its location from the IDs (idempotent).
    func deleteSnapshot(volumeId: String, snapshotId: String) async throws

    /// Replaces a volume's data with that of one of its snapshots, at a size of
    /// at least `sizeBytes`, and records `generation` with the data. No guest
    /// may have the volume open.
    ///
    /// Does nothing when the volume already records this generation or a later
    /// one. A call that failed or was cut short may leave a mix of old and
    /// restored data, so the caller repeats it until the generation is recorded.
    func restoreSnapshot(
        volumeId: String, snapshotId: String, attachment: DiskAttachment, sizeBytes: Int64, generation: Int64
    ) async throws

    /// The generation that the last finished `restoreSnapshot` recorded, or 0.
    func restoredGeneration(volumeId: String) async throws -> Int64

    /// Writes a snapshot as numbered `RBDDiff` files, from 0, and passes each to
    /// `deliver`, which must be done with the file when it returns.
    ///
    /// With `baseSnapshotId` a backend that can compare two snapshots writes only
    /// the difference to that one. It writes the whole snapshot when it can't
    /// compare them, or when the base is gone.
    func exportSnapshot(
        volumeId: String, snapshotId: String, baseSnapshotId: String?,
        deliver: @escaping (_ path: String, _ number: Int) async throws -> Void
    ) async throws -> SnapshotExportResult

    /// Creates a volume from files that `exportSnapshot` wrote, in the order they
    /// have to be applied: a whole snapshot first, then the differences to it.
    func createVolume(volumeId: String, format: DiskFormat, from export: ExportedSnapshotSource) async throws
        -> DiskAttachment

    /// Clones a volume into a new, independent volume (no shared backing chain)
    /// and returns the clone's attachment.
    func cloneVolume(
        sourceVolumeId: String, sourceAttachment: DiskAttachment, targetVolumeId: String
    ) async throws -> DiskAttachment

    /// Queries a volume's on-disk state.
    func volumeInfo(attachment: DiskAttachment) async throws -> VolumeInfoResult

    /// Looks up one backend-owned volume without asserting that every image
    /// visible to the backend belongs to this host.
    ///
    /// This distinction is load-bearing for shared RBD namespaces: `list`
    /// describes cluster state, not per-agent ownership. Reconciliation uses a
    /// targeted lookup for Ceph desired entries and retains full inventory only
    /// for local storage.
    func inspectVolume(volumeId: String) async throws -> DiskAttachment?

    /// Installs any host-side credential reference required by libvirt before
    /// a QEMU domain document containing `attachment` is defined or attached.
    /// Local and krbd paths need no preparation.
    func prepareAttachmentForQEMU(_ attachment: DiskAttachment) async throws

    /// Probes whether this concrete attachment can safely carry QEMU discard
    /// and cache-none/io_uring semantics. A negative result is not an error:
    /// callers emit only the supported subset and report the reason.
    func qemuBlockCapabilities(for attachment: DiskAttachment) async -> StorageBlockDeviceCapabilities

    /// Every volume whose data this backend currently holds, by id (STR-148).
    ///
    /// This is the agent's presence set for volume reconciliation: the
    /// backend's own inventory is the whole truth and there is no manifest to
    /// keep in step with it. A filesystem implementation must tolerate a
    /// half-written volume — a directory whose `qemu-img create` died partway
    /// through is *not* present, so the next sync re-drives the create over it.
    func listVolumes() async throws -> [String: DiskAttachment]
}

/// A Ceph backend whose credential can be permanently invalidated while old
/// reconciliation work still holds an actor reference. Invalidation is a
/// barrier: it rejects new operations immediately and returns only after work
/// already inside the backend has stopped using the credential.
public protocol CephStorageBackend: StorageBackend {
    /// Creates a volume as a copy-on-write clone of `baseVolumeId`, which holds
    /// an image's bytes in the same pool and namespace. Nil when that base is
    /// not in the pool.
    func cloneImageBase(
        baseVolumeId: String, targetVolumeId: String
    ) async throws -> DiskAttachment?

    func invalidateForCredentialRevocation() async
}

extension StorageBackend {
    public func adoptVolume(
        volumeId _: String, existingPath _: String, format _: DiskFormat
    ) async throws -> DiskAttachment {
        throw StorageBackendError.createFailed("this storage backend cannot adopt an existing volume path")
    }

    public func inspectVolume(volumeId: String) async throws -> DiskAttachment? {
        try await listVolumes()[volumeId]
    }

    public func restoreSnapshot(
        volumeId _: String, snapshotId _: String, attachment _: DiskAttachment, sizeBytes _: Int64,
        generation _: Int64
    ) async throws {
        throw StorageBackendError.restoreFailed("this storage backend cannot restore a snapshot")
    }

    public func restoredGeneration(volumeId _: String) async throws -> Int64 { 0 }

    public func exportSnapshot(
        volumeId _: String, snapshotId _: String, baseSnapshotId _: String?,
        deliver _: @escaping (_ path: String, _ number: Int) async throws -> Void
    ) async throws -> SnapshotExportResult {
        throw StorageBackendError.exportFailed("this storage backend cannot export a snapshot")
    }

    public func createVolume(
        volumeId _: String, format _: DiskFormat, from _: ExportedSnapshotSource
    ) async throws -> DiskAttachment {
        throw StorageBackendError.createFailed("this storage backend cannot use an exported snapshot")
    }

    public func prepareAttachmentForQEMU(_: DiskAttachment) async throws {}

    public func qemuBlockCapabilities(for _: DiskAttachment) async -> StorageBlockDeviceCapabilities {
        .unsupported
    }

}

// MARK: - Errors

public enum StorageBackendError: Error, LocalizedError, Sendable {
    case createFailed(String)
    case deleteFailed(String)
    case resizeFailed(String)
    case snapshotFailed(String)
    case restoreFailed(String)
    case exportFailed(String)
    case cloneFailed(String)
    case infoFailed(String)
    case volumeNotFound(String)
    case imageSourceUnavailable
    case unsupportedFormat(String)
    /// The storage filesystem cannot currently satisfy the write. Kept
    /// separate from host misconfiguration so freeing space always re-drives
    /// the blocked convergence at the same generation.
    case insufficientDiskSpace(String)
    /// A stable host prerequisite is missing or unusable (for example,
    /// qemu-img is missing or the storage path is not writable).
    case hostMisconfiguration(String)

    public var errorDescription: String? {
        switch self {
        case .createFailed(let reason):
            return "Volume creation failed: \(reason)"
        case .deleteFailed(let reason):
            return "Volume deletion failed: \(reason)"
        case .resizeFailed(let reason):
            return "Volume resize failed: \(reason)"
        case .snapshotFailed(let reason):
            return "Snapshot creation failed: \(reason)"
        case .restoreFailed(let reason):
            return "Snapshot restore failed: \(reason)"
        case .exportFailed(let reason):
            return "Snapshot export failed: \(reason)"
        case .cloneFailed(let reason):
            return "Volume clone failed: \(reason)"
        case .infoFailed(let reason):
            return "Volume info query failed: \(reason)"
        case .volumeNotFound(let volumeId):
            return "Volume not found: \(volumeId)"
        case .imageSourceUnavailable:
            return "Image source not available: cannot materialize a disk from an image"
        case .unsupportedFormat(let format):
            return "Unsupported disk format: \(format)"
        case .insufficientDiskSpace(let reason):
            return "Insufficient disk space: \(reason)"
        case .hostMisconfiguration(let reason):
            return "Host misconfiguration: \(reason)"
        }
    }
}
