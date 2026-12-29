import Fluent
import Vapor
import Foundation
import StratoShared

/// Lifecycle of a single artifact. Uploaded artifacts are born `.ready`;
/// URL-sourced artifacts move through `.pending` → `.downloading` →
/// `.ready`/`.error`. Only `.ready` artifacts count toward image compatibility
/// and are sent to agents.
public enum ArtifactStatus: String, Codable, CaseIterable, Sendable {
    case pending
    case downloading
    case ready
    case error
}

/// One typed file within an image's artifact set (see `ArtifactKind`).
///
/// This row is the sole authority for the stored bytes: their role, location,
/// format, size, checksum, and fetch lifecycle. Kernel/rootfs/initramfs
/// artifacts make an image usable by direct-kernel-boot hypervisors like
/// Firecracker; a disk-image artifact makes it usable by QEMU.
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class ImageArtifact: Model, @unchecked Sendable {
    static let schema = "image_artifacts"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "image_id")
    var image: Image

    @ProtocolEnum(key: "kind")
    var kind: ArtifactKind

    /// Disk format for `diskImage`/`rootfs`; nil for opaque blobs (`kernel`/`initramfs`).
    @OptionalEnum(key: "format")
    var format: ImageFormat?

    @ProtocolEnum(key: "architecture")
    var architecture: CPUArchitecture

    @Field(key: "filename")
    var filename: String

    @Field(key: "size")
    var size: Int64

    /// The guest-visible capacity encoded by a disk artifact, measured from
    /// its bytes at ingestion. Unlike `size`, this does not collapse a sparse
    /// qcow2 image to its stored object footprint.
    @OptionalField(key: "virtual_size")
    var virtualSize: Int64?

    @Field(key: "checksum")
    var checksum: String

    /// Caller-supplied SHA-256 for URL imports. The stored `checksum` is always
    /// computed from the bytes; this optional value is only the pre-publication
    /// expectation those bytes must match.
    @OptionalField(key: "expected_checksum")
    var expectedChecksum: String?

    /// Storage location (relative path from IMAGE_STORAGE_PATH).
    @Field(key: "storage_path")
    var storagePath: String

    /// Fetch lifecycle. `.ready` for uploaded artifacts; URL-sourced artifacts
    /// progress through pending/downloading before becoming `.ready`.
    @Enum(key: "status")
    var status: ArtifactStatus

    /// Source URL for URL-fetched artifacts; nil for uploaded ones.
    @OptionalField(key: "source_url")
    var sourceURL: String?

    @OptionalField(key: "download_progress")
    var downloadProgress: Int?

    @OptionalField(key: "error_message")
    var errorMessage: String?

    /// How many times a fetch worker has claimed this URL import. Bounded by
    /// `ImageImportLease.maxAttempts`; an import abandoned that many times is
    /// failed rather than retried forever.
    @Field(key: "fetch_attempts")
    var fetchAttempts: Int

    /// The claiming worker's token. Every write a fetch worker makes after its
    /// claim is conditional on this still being its token, so a worker that
    /// lost the artifact (deleted, replaced, or reclaimed after its lease
    /// lapsed) cannot overwrite what the current owner wrote.
    @OptionalField(key: "fetch_lease_token")
    var fetchLeaseToken: UUID?

    /// When the claiming worker's ownership lapses unless renewed. Compared
    /// only against PostgreSQL's `now()`, never a replica's wall clock.
    @OptionalField(key: "fetch_lease_expires_at")
    var fetchLeaseExpiresAt: Date?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        imageID: UUID,
        kind: ArtifactKind,
        format: ImageFormat?,
        architecture: CPUArchitecture,
        filename: String,
        size: Int64,
        virtualSize: Int64? = nil,
        checksum: String,
        storagePath: String,
        status: ArtifactStatus = .ready,
        sourceURL: String? = nil,
        expectedChecksum: String? = nil
    ) {
        self.id = id
        self.$image.id = imageID
        self.kind = kind
        self.format = format
        self.architecture = architecture
        self.filename = filename
        self.size = size
        self.virtualSize = virtualSize
        self.checksum = checksum
        self.storagePath = storagePath
        self.status = status
        self.sourceURL = sourceURL
        self.expectedChecksum = expectedChecksum
        self.fetchAttempts = 0
    }
}

extension ImageArtifact: Content {}

// MARK: - Public DTO

extension ImageArtifact {
    /// A ready row is usable only when all metadata required to retrieve and
    /// verify its bytes is complete. Disk-like artifacts also require a format.
    var isUsable: Bool {
        guard status == .ready, !filename.isEmpty, !storagePath.isEmpty,
            size >= 0, checksum.count == 64, checksum.allSatisfy(\.isHexDigit)
        else { return false }
        switch kind {
        case .diskImage, .rootfs:
            return format != nil
        case .kernel, .initramfs:
            return true
        case .unspecified, .UNRECOGNIZED:
            return false
        }
    }

    struct Public: Content {
        let id: UUID?
        let kind: ArtifactKind
        let format: ImageFormat?
        let architecture: CPUArchitecture
        let filename: String
        let size: Int64
        let checksum: String
        let status: ArtifactStatus
        let sourceURL: String?
        let downloadProgress: Int?
        let errorMessage: String?
    }

    /// Where the file came from, without what may grant access to it: the user
    /// info, the query (a presigned URL's signature) and the fragment. For
    /// responses and logs; the import itself uses the stored URL.
    static func publicSourceURL(_ sourceURL: String) -> String {
        guard var components = URLComponents(string: sourceURL) else {
            return String(sourceURL.prefix { $0 != "?" && $0 != "#" })
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? ""
    }

    func asPublic() -> Public {
        Public(
            id: self.id,
            kind: self.kind,
            format: self.format,
            architecture: self.architecture,
            filename: self.filename,
            size: self.size,
            checksum: self.checksum,
            status: self.status,
            sourceURL: self.sourceURL.map(Self.publicSourceURL),
            downloadProgress: self.downloadProgress,
            errorMessage: self.errorMessage
        )
    }
}
