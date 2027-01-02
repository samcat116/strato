import Foundation
import Logging
import StratoShared

#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// The "qemu-img on a filesystem directory" storage backend.
///
/// Owns the on-disk layout for managed volumes:
///
///     <volumeStoragePath>/<volumeId>/volume.<format>
///     <volumeStoragePath>/<volumeId>/snapshots/<snapshotId>.qcow2
///
/// and the single image → disk materialization path: sources are inspected
/// with `qemu-img info` and converted with `qemu-img convert` whenever the
/// requested format differs, so every hypervisor driver gets a correctly
/// formatted disk (a qcow2 cloud image becomes a raw rootfs for Firecracker,
/// not a byte-for-byte copy with the wrong name).
///
/// A snapshot is an independent, flattened qcow2 copy of its volume, never an
/// overlay backed by it (STR-375).
public actor FileSystemStorageBackend: StorageBackend {
    private let logger: Logger
    private let volumeStoragePath: String
    private let qemuImgPath: String
    private let fallocatePath: String
    private let imageSource: (any ImageSource)?
    private let exportPartBytes: Int
    private let runSubprocess: SubprocessRunner
    private let enumerateVolumeStore: @Sendable (String) throws -> [String]
    private let copyItem: @Sendable (String, String) throws -> Void
    private let removeItem: @Sendable (String) throws -> Void
    private let publishItem: @Sendable (String, String) throws -> Void
    private let freeDiskSpace: @Sendable (String) -> Int64?

    /// Default storage path for volumes (platform-specific)
    public static var defaultStoragePath: String {
        #if os(macOS)
        // On macOS, use user's data directory (writable without root)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/Application Support/strato/volumes"
        #else
        // On Linux, use system data directory
        return "/var/lib/strato/volumes"
        #endif
    }

    /// Default qemu-img path (platform-specific)
    public static var defaultQemuImgPath: String {
        #if os(macOS)
        // Homebrew's standard prefix follows the Mac's CPU architecture.
        #if arch(arm64)
        return "/opt/homebrew/bin/qemu-img"
        #else
        return "/usr/local/bin/qemu-img"
        #endif
        #else
        return "/usr/bin/qemu-img"
        #endif
    }

    /// Where the agent puts whole disk images for a while, such as downloads and
    /// conversions. The system's temporary directory is often kept in memory
    /// and too small for them. The agent empties this one when it starts.
    public static func scratchDirectory(volumeStoragePath: String) -> URL {
        URL(fileURLWithPath: volumeStoragePath, isDirectory: true)
            .appendingPathComponent(".scratch", isDirectory: true)
    }

    public init(
        logger: Logger,
        volumeStoragePath: String? = nil,
        qemuImgPath: String? = nil,
        fallocatePath: String = "/usr/bin/fallocate",
        imageSource: (any ImageSource)? = nil,
        enumerateVolumeStore: @escaping @Sendable (String) throws -> [String] = {
            try FileManager.default.contentsOfDirectory(atPath: $0)
        },
        copyItem: @escaping @Sendable (String, String) throws -> Void = {
            try FileManager.default.copyItem(atPath: $0, toPath: $1)
        },
        removeItem: @escaping @Sendable (String) throws -> Void = {
            try FileManager.default.removeItem(atPath: $0)
        },
        freeDiskSpace: @escaping @Sendable (String) -> Int64? = {
            HostPreflight.freeDiskSpace(atPath: $0)
        },
        publishItem: (@Sendable (String, String) throws -> Void)? = nil,
        exportPartBytes: Int = CephRBDStorageBackend.exportPartBytes,
        runSubprocess: @escaping SubprocessRunner = SubprocessBudget.run
    ) {
        self.logger = logger
        self.volumeStoragePath = volumeStoragePath ?? Self.defaultStoragePath
        self.qemuImgPath = qemuImgPath ?? Self.defaultQemuImgPath
        self.fallocatePath = fallocatePath
        self.imageSource = imageSource
        self.exportPartBytes = exportPartBytes
        self.runSubprocess = runSubprocess
        self.enumerateVolumeStore = enumerateVolumeStore
        self.copyItem = copyItem
        self.removeItem = removeItem
        self.freeDiskSpace = freeDiskSpace
        self.publishItem =
            publishItem ?? {
                try DurableFileWriter().publish(stagingPath: $0, to: $1)
            }

        // Ensure storage directory exists
        do {
            try DurableFileWriter().createDirectory(at: self.volumeStoragePath)
            logger.info(
                "Storage backend initialized",
                metadata: [
                    "storagePath": .string(self.volumeStoragePath),
                    "qemuImgPath": .string(self.qemuImgPath),
                ])
        } catch {
            logger.error(
                "Failed to create volume storage directory: \(error)",
                metadata: [
                    "storagePath": .string(self.volumeStoragePath)
                ])
        }
    }

    // MARK: - Path Layout

    /// The canonical path for a volume. The agent is the sole authority on
    /// this layout; the control plane only stores what gets reported back.
    public func volumePath(volumeId: String, format: DiskFormat) -> String {
        "\(volumeStoragePath)/\(volumeId)/volume.\(format.fileExtension)"
    }

    private func volumeDirectory(volumeId: String) -> String {
        "\(volumeStoragePath)/\(volumeId)"
    }

    private func legacyPathRecord(volumeId: String) -> String {
        "\(volumeDirectory(volumeId: volumeId))/.adopted-path"
    }

    private func rejectedVolumeMarker(volumeId: String) -> String {
        "\(volumeDirectory(volumeId: volumeId))/.rejected-by-admission"
    }

    private func restoreRecord(volumeId: String) -> String {
        "\(volumeDirectory(volumeId: volumeId))/.restored-generation"
    }

    private func snapshotPath(volumeId: String, snapshotId: String) -> String {
        "\(volumeStoragePath)/\(volumeId)/snapshots/\(snapshotId).qcow2"
    }

    // MARK: - Local live migration

    /// The marker pins cleanup to this attempt and this file. Never call
    /// deleteVolume here: that would also delete snapshots and adopted paths.
    private func migrationIdentity(_ path: String) throws -> Data {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1 else {
            throw LiveMigrationError.notEligible("expected a single regular managed disk")
        }
        return Data("\(info.st_dev):\(info.st_ino)".utf8)
    }

    /// A matching path alone does not identify the file this move published.
    package func ownsMigrationDisk(_ disk: MigrationDisk, move: UUID, attachment: DiskAttachment) throws -> Bool {
        let path = volumePath(volumeId: disk.id.uuidString, format: disk.format)
        let marker = volumeDirectory(volumeId: disk.id.uuidString) + "/.migration-" + move.uuidString
        guard attachment == .file(path: path, format: disk.format) else { return false }
        _ = try migrationIdentity(marker)
        return try Data(contentsOf: URL(fileURLWithPath: marker)) == migrationIdentity(path)
    }

    public func stageMigrationDisk(_ disk: MigrationDisk, move: UUID, source: DiskAttachment?) async throws
        -> DiskAttachment
    {
        let id = disk.id.uuidString
        let directory = volumeDirectory(volumeId: id)
        let path = volumePath(volumeId: id, format: disk.format)
        let marker = directory + "/.migration-" + move.uuidString
        let attachment = DiskAttachment.file(path: path, format: disk.format)
        if let source {
            var status = stat()
            guard source == attachment, lstat(directory, &status) == 0,
                status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                try FileManager.default.contentsOfDirectory(atPath: directory) == [(path as NSString).lastPathComponent]
            else { throw LiveMigrationError.notEligible("the disk has snapshots or unmanaged state") }
            let before = try migrationIdentity(path)
            let info = try await queryImageInfo(path: path, format: disk.format.protocolValue)
            guard info.virtualSize == disk.size, info.format == disk.format.protocolValue,
                info.backingFilename == nil, info.backingFilenameFormat == nil, info.encrypted != true,
                info.snapshots?.isEmpty ?? true, before == (try migrationIdentity(path))
            else { throw LiveMigrationError.notEligible("unsupported disk size, snapshot or backing chain") }
        } else {
            // Install the marker before publishing the canonical path. A
            // crash can leave staging data, never an unmarked serving copy.
            let writer = DurableFileWriter()
            do {
                try writer.createExclusiveDirectory(at: directory, permissions: 0o750)
            } catch {
                throw LiveMigrationError.notEligible("the destination disk directory is unavailable")
            }
            let staging = path + ".partial." + move.uuidString
            let result = try await runQemuImg(["create", "-f", disk.format.protocolValue, staging, "\(disk.size)"])
            guard result.terminationStatus == 0 else {
                throw LiveMigrationError.notEligible("could not create the destination disk")
            }
            try writer.write(migrationIdentity(staging), to: marker)
            try writer.publish(stagingPath: staging, to: path)
            return attachment
        }
        try DurableFileWriter().write(migrationIdentity(path), to: marker)
        return attachment
    }

    public func finishMigrationDisk(_ disk: MigrationDisk, move: UUID, remove: Bool, source: Bool = false) throws {
        let directory = volumeDirectory(volumeId: disk.id.uuidString)
        let path = volumePath(volumeId: disk.id.uuidString, format: disk.format)
        let marker = directory + "/.migration-" + move.uuidString
        var status = stat()
        let writer = DurableFileWriter()
        guard lstat(directory, &status) == 0 else {
            if errno == ENOENT {
                if remove { try writer.synchronizeRemoval(at: directory) }
                return
            }
            throw LiveMigrationError.notEligible("cannot inspect migration disk directory")
        }
        guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw LiveMigrationError.notEligible("migration disk directory changed")
        }
        let ownedDirectory = status.st_uid == geteuid()
        guard lstat(marker, &status) == 0 else {
            guard errno == ENOENT else {
                throw LiveMigrationError.notEligible("cannot inspect migration disk marker")
            }
            if remove || source {
                // Power loss during mkdir, qemu-img create, or the marker
                // write. Never reclaim an unmarked canonical disk. The only
                // private names are this attempt's partial and marker temp.
                let descriptor = try OwnedFileCleanup.lockDirectory(directory)
                defer { _ = close(descriptor) }
                let partial = (path as NSString).lastPathComponent + ".partial." + move.uuidString
                let name = (marker as NSString).lastPathComponent
                try OwnedFileCleanup.removeFiles(
                    in: directory, descriptor: descriptor, rejectUnsafeMatches: true
                ) { (!source && $0 == partial) || OwnedFileCleanup.isStagingName($0, for: name) }
                // rmdir cannot remove a directory holding another attempt,
                // a serving disk, snapshots, or any operator files.
                if remove && ownedDirectory {
                    if rmdir(directory) == 0 {
                        try writer.synchronizeRemoval(at: directory)
                    } else if errno != ENOTEMPTY && errno != EEXIST {
                        throw LiveMigrationError.manifestUnwritable
                    }
                }
            }
            // An unmarked destination may predate this move. On the
            // source, only a completed unlink may be acknowledged again.
            if source && remove, lstat(path, &status) == 0 || errno != ENOENT {
                throw LiveMigrationError.notEligible("missing source migration disk marker")
            }
            return
        }
        guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw LiveMigrationError.manifestUnwritable }
        if remove {
            let identity = try Data(contentsOf: URL(fileURLWithPath: marker))
            // A restart can fall between writing the marker and publishing.
            for candidate in source ? [path] : [path, path + ".partial." + move.uuidString] {
                if lstat(candidate, &status) == 0 {
                    guard try migrationIdentity(candidate) == identity, unlink(candidate) == 0 else {
                        throw LiveMigrationError.notEligible("migration disk changed before cleanup")
                    }
                } else if errno != ENOENT {
                    throw LiveMigrationError.notEligible("cannot inspect migration disk")
                }
            }
            try writer.synchronizeRemoval(at: path)
        }
        guard unlink(marker) == 0 else { throw LiveMigrationError.manifestUnwritable }
        try writer.synchronizeRemoval(at: marker)
        if remove {
            guard rmdir(directory) == 0 else { throw LiveMigrationError.manifestUnwritable }
            try writer.synchronizeRemoval(at: directory)
        }
    }

    // MARK: - Volume Creation

    public func createVolume(volumeId: String, sizeBytes: Int64, format: DiskFormat) async throws -> DiskAttachment {
        let path = volumePath(volumeId: volumeId, format: format)

        // Idempotent, like `materializeDisk`: a level-triggered sync may
        // re-drive a create whose success report was lost. `publishAtomically`
        // synchronizes the completed staging file before installing the
        // canonical name and synchronizes that directory before success.
        if FileManager.default.fileExists(atPath: path) {
            logger.debug("Volume already exists", metadata: ["volumeId": .string(volumeId)])
            return .file(path: path, format: format)
        }

        logger.info(
            "Creating volume",
            metadata: [
                "volumeId": .string(volumeId),
                "size": .stringConvertible(sizeBytes),
                "format": .string(format.protocolValue),
            ])

        try DurableFileWriter().createDirectory(at: volumeDirectory(volumeId: volumeId))

        try await publishAtomically(to: path) { stagingPath in
            let result = try await self.runQemuImg(["create", "-f", format.protocolValue, stagingPath, "\(sizeBytes)"])
            if result.terminationStatus != 0 {
                let output = result.combinedOutput
                self.logger.error(
                    "qemu-img create failed",
                    metadata: [
                        "volumeId": .string(volumeId),
                        "output": .string(output),
                    ])
                throw self.qemuImgFailure(
                    output: output, context: "qemu-img create", fallback: StorageBackendError.createFailed)
            }
        }

        logger.info(
            "Volume created successfully",
            metadata: [
                "volumeId": .string(volumeId),
                "path": .string(path),
            ])

        return .file(path: path, format: format)
    }

    public func createVolumeFromImage(
        volumeId: String, imageInfo: ImageInfo, format: DiskFormat, artifactKind: ArtifactKind
    ) async throws
        -> DiskAttachment
    {
        logger.info(
            "Creating volume from image",
            metadata: [
                "volumeId": .string(volumeId),
                "imageId": .string(imageInfo.imageID),
                "format": .string(format.protocolValue),
            ])

        return try await materializeDisk(
            at: volumePath(volumeId: volumeId, format: format),
            from: imageInfo,
            format: format,
            artifactKind: artifactKind
        )
    }

    // MARK: - Image Materialization

    public func materializeDisk(
        at path: String, from imageInfo: ImageInfo, format: DiskFormat, artifactKind: ArtifactKind = .diskImage
    ) async throws -> DiskAttachment {
        // Idempotent: a disk already materialized for this path (e.g. a VM
        // re-create after an agent restart) is reused, not overwritten. New
        // materializations synchronize the complete staging file before its
        // atomic rename and the directory afterwards, so success is durable
        // across both process crashes and unclean host shutdowns.
        //
        // There is deliberately no new completion-marker requirement here:
        // disks from older agents may already be live and guest-modified, so a
        // missing marker cannot safely authorize replacing them.
        if FileManager.default.fileExists(atPath: path) {
            logger.debug("Disk already materialized", metadata: ["path": .string(path)])
            return .file(path: path, format: format)
        }

        guard let imageSource else {
            throw StorageBackendError.imageSourceUnavailable
        }

        let cachedPath = try await imageSource.localImagePath(for: imageInfo, kind: artifactKind)
        let prepared: ImportedDiskImageValidation.PreparedImage
        do {
            prepared = try ImportedDiskImageValidation.prepare(
                filePath: cachedPath, scratchDirectory: Self.scratchDirectory(volumeStoragePath: volumeStoragePath))
        } catch {
            throw StorageBackendError.createFailed("Image import validation failed: \(error.localizedDescription)")
        }
        var retainPrepared = false
        defer { if !retainPrepared { prepared.remove() } }
        let sourcePath = prepared.path
        // The format is the one the image's own signature gives, never one
        // `qemu-img` probed (STR-481).
        let sourceFormat = prepared.format.rawValue
        let sourceVirtualSize: Int64
        do {
            let info = try await runQemuImg(ImportedImageInspection.arguments(for: prepared))
            guard info.terminationStatus == 0 else {
                throw StorageBackendError.createFailed("qemu-img info failed: \(info.combinedOutput)")
            }
            sourceVirtualSize = try ImportedImageInspection.requireSelfContained(
                info.standardOutput, image: prepared)
        } catch {
            retainPrepared = SubprocessBudget.preserveStaging(after: error)
            throw error
        }

        let destinationDirectory = (path as NSString).deletingLastPathComponent
        try DurableFileWriter().createDirectory(at: destinationDirectory)

        // Fail fast with a clear message when the destination filesystem
        // can't hold the disk — otherwise the copy/convert dies mid-write
        // with an opaque I/O error. The source's on-disk size is the upper
        // bound of what gets written (conversion output is sparse-friendly).
        if let sourceSize = (try? FileManager.default.attributesOfItem(atPath: sourcePath))?[.size] as? Int64,
            let free = freeDiskSpace(destinationDirectory),
            free < sourceSize
        {
            throw StorageBackendError.insufficientDiskSpace(
                "not enough free disk space to materialize \(path): "
                    + "need \(HostPreflight.byteString(sourceSize)), "
                    + "have \(HostPreflight.byteString(free)). Free up space on the filesystem backing "
                    + "\(destinationDirectory).")
        }

        // Every retry owns a fresh path. Retained output from an aborted
        // subprocess may still be in use and cannot authorize reclamation.
        let stagingPath = path + ".partial." + UUID().uuidString.lowercased()

        do {
            if sourceFormat == format.protocolValue {
                try copyItem(sourcePath, stagingPath)
            } else {
                // Source and target formats differ — convert instead of copying,
                // so e.g. a qcow2 image really becomes a raw disk.
                let result = try await runQemuImg(
                    [
                        "convert",
                        "-f", sourceFormat,
                        "-O", format.protocolValue,
                        sourcePath,
                        stagingPath,
                    ], budget: .imageWork(bytes: sourceVirtualSize))
                if result.terminationStatus != 0 {
                    let output = result.combinedOutput
                    logger.error(
                        "qemu-img convert failed",
                        metadata: [
                            "source": .string(sourcePath),
                            "target": .string(path),
                            "output": .string(output),
                        ])
                    throw qemuImgFailure(
                        output: output, context: "qemu-img convert", fallback: StorageBackendError.createFailed)
                }
            }

            // Flush the complete disk before publishing it, then flush the
            // directory entry before reporting success.
            try publishItem(stagingPath, path)
        } catch {
            retainPrepared = SubprocessBudget.preserveStaging(after: error)
            if !retainPrepared { try? FileManager.default.removeItem(atPath: stagingPath) }
            guard FileSystemError.isInsufficientDiskSpace(error) else { throw error }
            throw StorageBackendError.insufficientDiskSpace(
                "materializing \(path) ran out of space on the filesystem backing "
                    + "\(destinationDirectory). Free disk space or inodes, then retry. "
                    + "Underlying error: \(String(describing: error))")
        }

        logger.info(
            "Disk materialized from image",
            metadata: [
                "path": .string(path),
                "sourceImage": .string(sourcePath),
                "sourceFormat": .string(sourceFormat),
                "targetFormat": .string(format.protocolValue),
            ])

        return .file(path: path, format: format)
    }

    /// Give a historical VM-side disk a managed volume identity without
    /// copying or re-materializing its bytes. A hard link is deliberate: it is
    /// atomic, preserves a running hypervisor's open inode and old domain path,
    /// and makes cross-filesystem layouts fail closed instead of copying a disk
    /// while a guest may still be writing it.
    public func adoptVolume(
        volumeId: String, existingPath: String, format: DiskFormat
    ) async throws -> DiskAttachment {
        let canonicalPath = volumePath(volumeId: volumeId, format: format)
        if FileManager.default.fileExists(atPath: canonicalPath) {
            return .file(path: canonicalPath, format: format)
        }
        guard FileManager.default.fileExists(atPath: existingPath) else {
            throw StorageBackendError.volumeNotFound(existingPath)
        }

        let directory = volumeDirectory(volumeId: volumeId)
        try DurableFileWriter().createDirectory(at: directory)
        do {
            try FileManager.default.linkItem(atPath: existingPath, toPath: canonicalPath)
            try DurableFileWriter().write(
                Data(existingPath.utf8), to: legacyPathRecord(volumeId: volumeId))
        } catch {
            try? FileManager.default.removeItem(atPath: canonicalPath)
            throw StorageBackendError.createFailed(
                "cannot adopt existing volume \(existingPath) as \(volumeId): \(error.localizedDescription). "
                    + "The VM disk and volume store must be on the same filesystem.")
        }

        logger.info(
            "Adopted historical VM disk as managed volume",
            metadata: [
                "volumeId": .string(volumeId),
                "existingPath": .string(existingPath),
                "managedPath": .string(canonicalPath),
            ])
        return .file(path: canonicalPath, format: format)
    }

    // MARK: - Volume Deletion

    public func deleteVolume(volumeId: String) async throws {
        let volumeDir = volumeDirectory(volumeId: volumeId)

        logger.info("Deleting volume", metadata: ["volumeId": .string(volumeId)])

        if FileManager.default.fileExists(atPath: volumeDir) {
            // An adopted disk has two hard links to the same inode. Remove the
            // historical name only if it still names that exact file; an
            // operator replacing the old path after cutover must never have
            // their replacement deleted as collateral damage.
            let recordPath = legacyPathRecord(volumeId: volumeId)
            if let legacyPath = try? String(contentsOfFile: recordPath, encoding: .utf8),
                let managedPath = try? requireManagedVolumePath(in: volumeDir),
                let managed = try? FileManager.default.attributesOfItem(
                    atPath: managedPath),
                let legacy = try? FileManager.default.attributesOfItem(atPath: legacyPath),
                Self.sameFile(managed, legacy)
            {
                try removeItem(legacyPath)
            }
            try removeItem(volumeDir)
            logger.info("Volume deleted", metadata: ["volumeId": .string(volumeId)])
        } else {
            logger.warning(
                "Volume directory not found",
                metadata: [
                    "volumeId": .string(volumeId),
                    "path": .string(volumeDir),
                ])
        }
    }

    public func rejectVolume(volumeId: String) async throws {
        let volumeDir = volumeDirectory(volumeId: volumeId)
        guard FileManager.default.fileExists(atPath: volumeDir) else { return }

        // The marker is the durable safety boundary. If deletion fails after
        // this write, a restarted agent still cannot inventory the artifact as
        // a healthy volume and bypass the admission refusal that created it.
        try DurableFileWriter().write(
            Data(), to: rejectedVolumeMarker(volumeId: volumeId), permissions: 0o600)
        do {
            try await deleteVolume(volumeId: volumeId)
        } catch {
            logger.error(
                "Admission-rejected volume remains quarantined until deletion succeeds",
                metadata: [
                    "volumeId": .string(volumeId),
                    "error": .string(error.localizedDescription),
                ])
        }
    }

    private func requireManagedVolumePath(in directory: String) throws -> String {
        for format in DiskFormat.knownCases {
            let path = "\(directory)/volume.\(format.fileExtension)"
            if FileManager.default.fileExists(atPath: path) { return path }
        }
        throw StorageBackendError.volumeNotFound(directory)
    }

    // Foundation defines file attributes as heterogeneous dictionaries;
    // keeping its exact API type avoids inventing an incomplete wrapper.
    private static func sameFile(
        _ lhs: [FileAttributeKey: Any], _ rhs: [FileAttributeKey: Any]
    ) -> Bool {
        let lhsSystem = lhs[.systemNumber] as? NSNumber
        let rhsSystem = rhs[.systemNumber] as? NSNumber
        let lhsFile = lhs[.systemFileNumber] as? NSNumber
        let rhsFile = rhs[.systemFileNumber] as? NSNumber
        guard let lhsSystem, let rhsSystem, let lhsFile, let rhsFile else { return false }
        return lhsSystem == rhsSystem && lhsFile == rhsFile
    }

    // MARK: - Volume Resize

    public func resizeVolume(attachment: DiskAttachment, newSizeBytes: Int64) async throws {
        guard case .file(let protocolFile) = attachment.value else {
            throw StorageBackendError.resizeFailed(
                "filesystem storage cannot resize non-file attachment \(attachment)")
        }
        logger.info(
            "Resizing volume",
            metadata: [
                "path": .string(protocolFile.path),
                "newSize": .stringConvertible(newSizeBytes),
            ])

        let result = try await runQemuImg(
            ["resize", "-f", protocolFile.format.protocolValue, protocolFile.path, "\(newSizeBytes)"])
        if result.terminationStatus != 0 {
            let output = result.combinedOutput
            logger.error(
                "qemu-img resize failed",
                metadata: [
                    "path": .string(protocolFile.path),
                    "output": .string(output),
                ])
            throw qemuImgFailure(output: output, context: "qemu-img resize", fallback: StorageBackendError.resizeFailed)
        }

        logger.info(
            "Volume resized successfully",
            metadata: [
                "path": .string(protocolFile.path),
                "newSize": .stringConvertible(newSizeBytes),
            ])
    }

    // MARK: - Snapshots

    /// Captures a snapshot as an independent, flattened qcow2 copy of the
    /// volume (STR-375).
    ///
    /// A snapshot must keep returning its capture-time bytes after the volume
    /// is attached and written again. The original design, an empty qcow2
    /// overlay backed by the volume, could not: every block the overlay had not
    /// overridden was read through to the live volume, so a guest write after
    /// capture silently changed the snapshot. A full copy shares no backing
    /// chain with the volume (or with any image the volume was built from), so
    /// its lifetime is its own: deleting the volume's other snapshots, or
    /// writing the volume, cannot change it.
    ///
    /// The cost is a read of the volume's allocated data and a write of the
    /// same amount, the same trade `cloneVolume` makes. Admission already
    /// reserves the volume's full virtual size for a local snapshot, which
    /// bounds the copy.
    ///
    /// The source is read as the format the volume was created in, so raw
    /// volumes snapshot correctly too. The copy itself is always qcow2: that
    /// keeps sparse regions compact and the derived path stable.
    public func createSnapshot(
        volumeId: String, snapshotId: String, attachment: DiskAttachment
    ) async throws -> String {
        guard case .file(let protocolFile) = attachment.value else {
            throw StorageBackendError.snapshotFailed(
                "filesystem storage cannot snapshot non-file attachment \(attachment)")
        }
        let snapshotPath = snapshotPath(volumeId: volumeId, snapshotId: snapshotId)

        // Snapshot capture is level-triggered. The artifact may have been
        // durably published before a crash but its inventory record may not
        // have been saved yet. Re-copying would silently move the requested
        // point in time to "now", so a published canonical path is retained
        // unchanged on retry. It is independent of the volume, so the volume
        // having been written since publication does not change it either.
        if FileManager.default.fileExists(atPath: snapshotPath) {
            logger.debug(
                "Snapshot already exists",
                metadata: [
                    "volumeId": .string(volumeId),
                    "snapshotId": .string(snapshotId),
                    "path": .string(snapshotPath),
                ])
            return snapshotPath
        }

        logger.info(
            "Creating snapshot",
            metadata: [
                "volumeId": .string(volumeId),
                "snapshotId": .string(snapshotId),
                "volumePath": .string(protocolFile.path),
            ])

        let sourceFormat = protocolFile.format.protocolValue
        let sourceInfo = try await queryImageInfo(path: protocolFile.path, format: sourceFormat)

        // A copy occupies real space, so refuse before the first write when
        // the volume's allocated footprint cannot fit, exactly like a clone.
        try requireCopyCapacity(
            requiredBytes: sourceInfo.actualSize,
            destinationPath: snapshotPath,
            destinationDirectory: volumeStoragePath,
            operation: "snapshot volume")
        let snapshotDirectory = (snapshotPath as NSString).deletingLastPathComponent
        try DurableFileWriter().createDirectory(at: snapshotDirectory)

        // `convert` without `-U`: unlike inspection, a copy must not read an
        // image a running guest holds open for writing, because the result
        // would be torn. The image lock makes that refusal QEMU's, not ours.
        try await publishAtomically(to: snapshotPath) { stagingPath in
            let result = try await self.runQemuImg(
                [
                    "convert",
                    "-f", sourceFormat,
                    "-O", "qcow2",
                    protocolFile.path,
                    stagingPath,
                ], budget: .imageWork(bytes: sourceInfo.virtualSize))
            if result.terminationStatus != 0 {
                let output = result.combinedOutput
                self.logger.error(
                    "qemu-img snapshot copy failed",
                    metadata: [
                        "volumeId": .string(volumeId),
                        "output": .string(output),
                    ])
                throw self.qemuImgFailure(
                    output: output, context: "qemu-img convert snapshot",
                    fallback: StorageBackendError.snapshotFailed)
            }
        }

        logger.info(
            "Snapshot created successfully",
            metadata: [
                "volumeId": .string(volumeId),
                "snapshotId": .string(snapshotId),
                "path": .string(snapshotPath),
            ])

        return snapshotPath
    }

    /// Deletes a snapshot. The path is derived from the IDs — the same
    /// derivation `createSnapshot` uses — rather than trusted from the wire,
    /// so deletion works even when the control plane never recorded the path
    /// (e.g. the create succeeded but its response was lost). A missing file
    /// is not an error: deletion is idempotent.
    public func deleteSnapshot(volumeId: String, snapshotId: String) async throws {
        let snapshotPath = snapshotPath(volumeId: volumeId, snapshotId: snapshotId)

        logger.info(
            "Deleting snapshot",
            metadata: [
                "volumeId": .string(volumeId),
                "snapshotId": .string(snapshotId),
                "path": .string(snapshotPath),
            ])

        if FileManager.default.fileExists(atPath: snapshotPath) {
            try FileManager.default.removeItem(atPath: snapshotPath)
            logger.info("Snapshot deleted", metadata: ["path": .string(snapshotPath)])
        } else {
            logger.warning("Snapshot not found", metadata: ["path": .string(snapshotPath)])
        }
    }

    // MARK: - Snapshot Restore

    /// Writes the snapshot's data to a new file and renames it over the volume,
    /// so a restore that is cut short leaves the volume as it was.
    public func restoreSnapshot(
        volumeId: String, snapshotId: String, attachment: DiskAttachment, sizeBytes: Int64, generation: Int64
    ) async throws {
        guard case .file(let volume) = attachment.value else {
            throw StorageBackendError.restoreFailed(
                "filesystem storage cannot restore non-file attachment \(attachment)")
        }
        guard try await restoredGeneration(volumeId: volumeId) < generation else { return }
        let snapshotPath = snapshotPath(volumeId: volumeId, snapshotId: snapshotId)
        guard FileManager.default.fileExists(atPath: snapshotPath) else {
            throw StorageBackendError.restoreFailed("snapshot \(snapshotId) is not on this host")
        }
        logger.info(
            "Restoring snapshot",
            metadata: ["volumeId": .string(volumeId), "snapshotId": .string(snapshotId)])

        let snapshot = try await queryImageInfo(path: snapshotPath, format: "qcow2")
        // Until the rename there are two copies of the volume.
        try requireCopyCapacity(
            requiredBytes: snapshot.actualSize, destinationPath: volume.path,
            destinationDirectory: volumeStoragePath, operation: "restore a snapshot")

        let legacyPath: String?
        do {
            legacyPath = try String(contentsOfFile: legacyPathRecord(volumeId: volumeId), encoding: .utf8)
        } catch  where FileSystemError.isFileNotFound(error) {
            legacyPath = nil
        }

        try await publishAtomically(to: volume.path, preservingLinkAt: legacyPath) { stagingPath in
            let copy = try await self.runQemuImg(
                [
                    "convert", "-f", "qcow2", "-O", volume.format.protocolValue, snapshotPath, stagingPath,
                ], budget: .imageWork(bytes: snapshot.virtualSize))
            guard copy.terminationStatus == 0 else {
                throw self.qemuImgFailure(
                    output: copy.combinedOutput, context: "qemu-img convert restore",
                    fallback: StorageBackendError.restoreFailed)
            }
            guard snapshot.virtualSize < sizeBytes else { return }
            let resize = try await self.runQemuImg(
                ["resize", "-f", volume.format.protocolValue, stagingPath, "\(sizeBytes)"])
            guard resize.terminationStatus == 0 else {
                throw self.qemuImgFailure(
                    output: resize.combinedOutput, context: "qemu-img resize restore",
                    fallback: StorageBackendError.restoreFailed)
            }
        }
        try DurableFileWriter().write(Data("\(generation)".utf8), to: restoreRecord(volumeId: volumeId))
        logger.info(
            "Snapshot restored",
            metadata: ["volumeId": .string(volumeId), "snapshotId": .string(snapshotId)])
    }

    // MARK: - Snapshot Export

    /// A local snapshot is one whole qcow2 file, so there is nothing to compare
    /// it with: every export is a full one.
    public func exportSnapshot(
        volumeId: String, snapshotId: String, baseSnapshotId _: String?,
        deliver: @escaping (_ path: String, _ number: Int) async throws -> Void
    ) async throws -> SnapshotExportResult {
        let snapshotPath = snapshotPath(volumeId: volumeId, snapshotId: snapshotId)
        guard FileManager.default.fileExists(atPath: snapshotPath) else {
            throw StorageBackendError.exportFailed("snapshot \(snapshotId) is not on this host")
        }
        let staging = "\(volumeDirectory(volumeId: volumeId))/.export-\(snapshotId)"
        return try await withStagingDirectory(staging) { directory in
            let snapshot = try await self.queryImageInfo(path: snapshotPath, format: "qcow2")
            try self.requireCopyCapacity(
                requiredBytes: snapshot.actualSize + Int64(self.exportPartBytes), destinationPath: directory,
                destinationDirectory: self.volumeStoragePath, operation: "export a snapshot")
            let raw = "\(directory)/snapshot.raw"
            let copy = try await self.runQemuImg(
                ["convert", "-f", "qcow2", "-O", "raw", snapshotPath, raw],
                budget: .imageWork(bytes: snapshot.virtualSize))
            guard copy.terminationStatus == 0 else {
                throw self.qemuImgFailure(
                    output: copy.combinedOutput, context: "qemu-img convert export",
                    fallback: StorageBackendError.exportFailed)
            }
            let writer = RBDDiffPartWriter(
                directory: directory, partBytes: self.exportPartBytes, deliver: deliver)
            try await RBDDiffFile.write(raw, to: writer)
            return SnapshotExportResult(partCount: writer.partCount, incremental: false)
        }
    }

    public func createVolume(
        volumeId: String, format: DiskFormat, from export: ExportedSnapshotSource
    ) async throws -> DiskAttachment {
        let path = volumePath(volumeId: volumeId, format: format)
        if FileManager.default.fileExists(atPath: path) { return .file(path: path, format: format) }

        let staging = "\(volumeDirectory(volumeId: volumeId))/.import"
        return try await withStagingDirectory(staging) { directory in
            try self.requireCopyCapacity(
                requiredBytes: export.peakBytes(converting: format != .raw), destinationPath: path,
                destinationDirectory: self.volumeStoragePath, operation: "create a volume from an exported snapshot")
            let raw = "\(directory)/volume.raw"
            for number in 0..<export.partCount {
                let part = "\(directory)/part"
                try await export.fetch(number, part)
                try RBDDiffFile.apply(part, to: raw, maximumSize: UInt64(export.volumeSizeBytes))
                try FileManager.default.removeItem(atPath: part)
            }
            guard ProcessRunner.fileSize(atPath: raw) == export.volumeSizeBytes else {
                throw StorageBackendError.createFailed("the exported snapshot is not complete")
            }
            if format == .raw {
                try DurableFileWriter().publish(stagingPath: raw, to: path)
            } else {
                try await self.publishAtomically(to: path) { stagingPath in
                    let copy = try await self.runQemuImg(
                        ["convert", "-f", "raw", "-O", format.protocolValue, raw, stagingPath],
                        budget: .imageWork(bytes: export.volumeSizeBytes))
                    guard copy.terminationStatus == 0 else {
                        throw self.qemuImgFailure(
                            output: copy.combinedOutput, context: "qemu-img convert import",
                            fallback: StorageBackendError.createFailed)
                    }
                }
            }
            self.logger.info("Volume created from an exported snapshot", metadata: ["volumeId": .string(volumeId)])
            return .file(path: path, format: format)
        }
    }

    /// Starts from an empty directory, because an agent that stopped halfway
    /// leaves its files behind.
    private func withStagingDirectory<Result>(
        _ directory: String, _ body: (String) async throws -> Result
    ) async throws -> Result {
        if FileManager.default.fileExists(atPath: directory) { try FileManager.default.removeItem(atPath: directory) }
        try DurableFileWriter().createDirectory(at: directory)
        do {
            let result = try await body(directory)
            try? FileManager.default.removeItem(atPath: directory)
            return result
        } catch {
            if !SubprocessBudget.preserveStaging(after: error) {
                try? FileManager.default.removeItem(atPath: directory)
            }
            throw error
        }
    }

    public func restoredGeneration(volumeId: String) async throws -> Int64 {
        let path = restoreRecord(volumeId: volumeId)
        guard FileManager.default.fileExists(atPath: path) else { return 0 }
        guard let generation = Int64(try String(contentsOfFile: path, encoding: .utf8)) else {
            throw StorageBackendError.restoreFailed("the restore record \(path) is unreadable")
        }
        return generation
    }

    // MARK: - Volume Clone

    /// Clones a volume into a new, fully independent volume of the same
    /// format. `qemu-img convert` produces a flattened copy, so the clone
    /// shares no backing chain with the source.
    public func cloneVolume(
        sourceVolumeId: String, sourceAttachment: DiskAttachment, targetVolumeId: String
    ) async throws -> DiskAttachment {
        guard case .file(let protocolFile) = sourceAttachment.value else {
            throw StorageBackendError.cloneFailed(
                "filesystem storage cannot clone non-file attachment \(sourceAttachment)")
        }
        let format = protocolFile.format
        let sourceInfo = try await queryImageInfo(path: protocolFile.path, format: format.protocolValue)
        let targetPath = volumePath(volumeId: targetVolumeId, format: format)

        // Idempotent for the same reason `createVolume` is: a clone is how a
        // volume with a clone create-strategy comes into existence, and that
        // strategy is re-driven by every level-triggered sync until the volume
        // is observed present.
        if FileManager.default.fileExists(atPath: targetPath) {
            logger.debug("Clone target already exists", metadata: ["targetVolumeId": .string(targetVolumeId)])
            return .file(path: targetPath, format: format)
        }

        logger.info(
            "Cloning volume",
            metadata: [
                "sourceVolumeId": .string(sourceVolumeId),
                "targetVolumeId": .string(targetVolumeId),
                "sourcePath": .string(protocolFile.path),
                "format": .string(format.protocolValue),
            ])

        try requireCopyCapacity(
            requiredBytes: sourceInfo.actualSize,
            destinationPath: targetPath,
            destinationDirectory: volumeStoragePath,
            operation: "clone volume")
        try DurableFileWriter().createDirectory(
            at: volumeDirectory(volumeId: targetVolumeId))

        try await publishAtomically(to: targetPath) { stagingPath in
            let result = try await self.runQemuImg(
                [
                    "convert",
                    "-f", format.protocolValue,
                    "-O", format.protocolValue,
                    protocolFile.path,
                    stagingPath,
                ], budget: .imageWork(bytes: sourceInfo.virtualSize))
            if result.terminationStatus != 0 {
                let output = result.combinedOutput
                self.logger.error(
                    "qemu-img clone failed",
                    metadata: [
                        "sourceVolumeId": .string(sourceVolumeId),
                        "output": .string(output),
                    ])
                throw self.qemuImgFailure(
                    output: output, context: "qemu-img clone", fallback: StorageBackendError.cloneFailed)
            }
        }

        logger.info(
            "Volume cloned successfully",
            metadata: [
                "sourceVolumeId": .string(sourceVolumeId),
                "targetVolumeId": .string(targetVolumeId),
                "targetPath": .string(targetPath),
            ])

        return .file(path: targetPath, format: format)
    }

    /// Refuse copy-shaped operations before their first destination write.
    /// `qemu-img info`'s actual-size figure is the source's allocated
    /// footprint, unlike the sparse file's apparent virtual length.
    private func requireCopyCapacity(
        requiredBytes required: Int64,
        destinationPath: String,
        destinationDirectory: String,
        operation: String
    ) throws {
        guard let free = freeDiskSpace(destinationDirectory), free < required else { return }
        throw StorageBackendError.insufficientDiskSpace(
            "not enough free disk space to \(operation) at \(destinationPath): "
                + "need \(HostPreflight.byteString(required)), "
                + "have \(HostPreflight.byteString(free)). Free up space on the filesystem backing "
                + "\(destinationDirectory).")
    }

    // MARK: - Volume Info

    public func volumeInfo(attachment: DiskAttachment) async throws -> VolumeInfoResult {
        guard case .file(let protocolFile) = attachment.value else {
            throw StorageBackendError.infoFailed(
                "filesystem storage cannot inspect non-file attachment \(attachment)")
        }
        logger.debug("Getting volume info", metadata: ["path": .string(protocolFile.path)])

        let format = protocolFile.format.protocolValue
        let info = try await queryImageInfo(path: protocolFile.path, format: format)

        return VolumeInfoResult(
            actualSize: info.actualSize,
            virtualSize: info.virtualSize,
            format: format,
            dirty: info.dirty ?? false,
            encrypted: info.encrypted ?? false
        )
    }

    /// Every complete volume in the store, keyed by the canonical uppercase
    /// form of its id (STR-148).
    ///
    /// "Complete" is doing real work here: the check is for the *published*
    /// `volume.<ext>` file. Every current write path stages elsewhere,
    /// synchronizes the staging file, renames it, and synchronizes its
    /// directory, so a create that did not durably publish reports as absent
    /// and the next sync re-drives it. Deliberately no `qemu-img info` — this
    /// runs on every sync, and one subprocess per volume per sync is not
    /// affordable on a dense host.
    public func listVolumes() async throws -> [String: DiskAttachment] {
        // "No store yet" and "a store I cannot read" are emphatically different
        // answers, and collapsing them into `[:]` was a data-loss bug: an empty
        // inventory is *authoritative* to both consumers — the reconciler plans
        // a create for every volume the sync wants, and the observed report's
        // full-list semantics confirm deletions that never happened. The store
        // is created lazily on first write, so its genuine absence is the
        // ordinary state of a fresh host and really is an empty inventory.
        // Anything else — EACCES, EIO on a network-backed store, EMFILE on a
        // dense host — is the agent being unable to answer, and it throws.
        guard let store = try inventoryStatus(at: volumeStoragePath) else {
            logger.debug(
                "Volume store does not exist yet; reporting no volumes",
                metadata: ["storagePath": .string(volumeStoragePath)])
            return [:]
        }
        guard store.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw StorageBackendError.hostMisconfiguration(
                "the volume store path \(volumeStoragePath) is a file, not a directory; "
                    + "point `volume_storage_dir` at a directory the agent can write.")
        }

        let entries: [String]
        do {
            entries = try enumerateVolumeStore(volumeStoragePath)
        } catch  where FileSystemError.isFileNotFound(error) {
            // A child can vanish while Foundation builds the returned names.
            // The observed Darwin error wraps that ENOENT in
            // NSFileReadUnknownError (Cocoa 256), even though the store itself
            // remains readable. Retry the authoritative scan once after
            // teardown has finished removing the entry.
            logger.debug(
                "A volume entry disappeared during inventory; retrying the scan",
                metadata: [
                    "storagePath": .string(volumeStoragePath),
                    "error": .string(error.localizedDescription),
                ])
            do {
                entries = try enumerateVolumeStore(volumeStoragePath)
            } catch {
                throw unreadableVolumeStore(error)
            }
        } catch {
            throw unreadableVolumeStore(error)
        }

        var volumes: [String: DiskAttachment] = [:]
        for entry in entries {
            guard let volumeId = UUID(uuidString: entry)?.uuidString else { continue }
            if try inventoryStatus(at: rejectedVolumeMarker(volumeId: entry)) != nil {
                do {
                    try await deleteVolume(volumeId: entry)
                } catch {
                    throw StorageBackendError.deleteFailed(
                        "admission-rejected volume \(volumeId) remains quarantined at "
                            + "\(volumeDirectory(volumeId: entry)): \(error.localizedDescription)")
                }
                continue
            }
            for format in DiskFormat.knownCases {
                let path = volumePath(volumeId: entry, format: format)
                if try inventoryStatus(at: path) != nil {
                    volumes[volumeId] = .file(path: path, format: format)
                    break
                }
            }
        }
        return volumes
    }

    /// `fileExists` also returns false on I/O and permission failures. Only
    /// ENOENT is evidence of absence in a complete inventory.
    private func inventoryStatus(at path: String) throws -> stat? {
        var status = stat()
        guard stat(path, &status) == 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw StorageBackendError.hostMisconfiguration(
                "cannot inspect \(path) during volume inventory: \(String(cString: strerror(code)))")
        }
        return status
    }

    private func unreadableVolumeStore(_ error: Error) -> StorageBackendError {
        logger.error(
            "Volume store exists but cannot be read; this host cannot account for its volumes",
            metadata: [
                "storagePath": .string(volumeStoragePath),
                "error": .string(error.localizedDescription),
            ])
        return .hostMisconfiguration(
            "cannot enumerate the volume store at \(volumeStoragePath): "
                + "\(error.localizedDescription). Ensure the agent user can read it.")
    }

    /// Runs `write` against a staging path, synchronizes its completed bytes,
    /// publishes it to `path` with a same-directory rename, and synchronizes
    /// the directory entry.
    ///
    /// This makes a canonical file's existence a sound completeness signal for
    /// volumes and snapshots published by this build. Without the file and
    /// directory synchronization, power loss could leave a canonical name
    /// pointing at incomplete or stale bytes.
    private func publishAtomically(
        to path: String, preservingLinkAt legacyPath: String? = nil, _ write: (String) async throws -> Void
    ) async throws {
        let stagingPath = path + ".partial." + UUID().uuidString.lowercased()
        do {
            try await write(stagingPath)
            if let legacyPath {
                try publishAdoptedDisk(stagingPath: stagingPath, to: path, legacyPath: legacyPath)
            } else {
                try publishItem(stagingPath, path)
            }
        } catch {
            if !SubprocessBudget.preserveStaging(after: error) {
                try? FileManager.default.removeItem(atPath: stagingPath)
            }
            throw error
        }
    }

    /// Keep the VM's original name throughout conversion and resizing. Only
    /// detach it once staging succeeds, and only if it still names this disk.
    private func publishAdoptedDisk(stagingPath: String, to path: String, legacyPath: String) throws {
        let files = FileManager.default
        let legacy: [FileAttributeKey: Any]?
        do {
            legacy = try files.attributesOfItem(atPath: legacyPath)
        } catch  where FileSystemError.isFileNotFound(error) {
            // A previous restore may have stopped between unlink and relink.
            legacy = nil
        }
        if let legacy {
            guard Self.sameFile(try files.attributesOfItem(atPath: path), legacy) else {
                // An operator has replaced the old path. Leave their file alone.
                try publishItem(stagingPath, path)
                return
            }
            try files.removeItem(atPath: legacyPath)
        }

        // A sync failure can happen on either side of rename. Reconnect the
        // name to whichever inode is canonical before surfacing that failure.
        let publication = Result { try publishItem(stagingPath, path) }
        try files.linkItem(atPath: path, toPath: legacyPath)
        try publication.get()
    }

    // MARK: - QEMU block capabilities

    /// Probes the actual filesystem and QEMU I/O stack used by `attachment`.
    /// Both probes fail closed and are read-only with respect to volume data:
    /// hole punching happens on a temporary sibling file, while qemu-img opens
    /// the unattached volume read-only with the exact cache/aio pair we would
    /// put in libvirt XML.
    public func qemuBlockCapabilities(
        for attachment: DiskAttachment
    ) async -> StorageBlockDeviceCapabilities {
        guard case .file(let protocolFile) = attachment.value else {
            return .unsupported
        }

        let discard = await probeHolePunching(beside: protocolFile.path)
        let direct = await probeDirectIO(path: protocolFile.path, format: protocolFile.format)
        return StorageBlockDeviceCapabilities(
            discardSupported: discard == nil,
            discardUnavailableReason: discard,
            directIOSupported: direct == nil,
            directIOUnavailableReason: direct)
    }

    private func probeHolePunching(beside volumePath: String) async -> String? {
        #if os(Linux)
        let directory = (volumePath as NSString).deletingLastPathComponent
        let path = (directory as NSString).appendingPathComponent(
            ".strato-discard-probe-\(UUID().uuidString.lowercased())")
        var retainProbe = false
        defer { if !retainProbe { try? FileManager.default.removeItem(atPath: path) } }
        do {
            try Data(repeating: 0x5a, count: 4096).write(
                to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            let result = try await runSubprocess(
                URL(fileURLWithPath: fallocatePath),
                ["--keep-size", "--punch-hole", "--offset", "0", "--length", "4096", path], .inspection)
            guard result.terminationStatus == 0 else {
                return "the backing filesystem rejected a hole-punch probe (exit \(result.terminationStatus))"
            }
            return nil
        } catch {
            retainProbe = SubprocessBudget.preserveStaging(after: error)
            return "the backing filesystem hole-punch probe could not run: \(error.localizedDescription)"
        }
        #else
        return "safe file deallocation is probed only on Linux hypervisor hosts"
        #endif
    }

    private func probeDirectIO(
        path: String, format: DiskFormat
    ) async -> String? {
        #if os(Linux)
        do {
            let result = try await runSubprocess(
                URL(fileURLWithPath: qemuImgPath),
                [
                    "bench", "-c", "1", "-d", "1", "-f", format.protocolValue,
                    "-i", "io_uring", "-t", "none", "-s", "512", path,
                ], .inspection)
            guard result.terminationStatus == 0 else {
                return
                    "qemu-img rejected cache=none with io_uring on this file, kernel, or QEMU build "
                    + "(exit \(result.terminationStatus))"
            }
            return nil
        } catch {
            return "the qemu-img cache=none/io_uring probe could not run: \(error.localizedDescription)"
        }
        #else
        return "io_uring direct I/O is available only on Linux hypervisor hosts"
        #endif
    }

    // MARK: - qemu-img Helpers

    private func runQemuImg(_ arguments: [String], budget: SubprocessBudget? = nil) async throws -> ProcessResult {
        do {
            let executable = URL(fileURLWithPath: qemuImgPath)
            return try await runSubprocess(
                executable, arguments, budget ?? .storage(executable: executable, arguments: arguments))
        } catch  where SubprocessBudget.preserveStaging(after: error) {
            throw error
        } catch let error as StorageBackendError {
            throw error
        } catch {
            // A spawn failure is a host problem (binary missing, not
            // executable), not an operation problem: classify it as permanent
            // with the fix, so the reconciler stops retrying and the operator
            // sees what to install.
            throw StorageBackendError.hostMisconfiguration(
                "failed to launch qemu-img at \(qemuImgPath): \(error.localizedDescription). "
                    + "If QEMU tools are not installed, install them "
                    + "(Debian/Ubuntu: `apt install qemu-utils`, macOS: `brew install qemu`).")
        }
    }

    /// Classifies a non-zero qemu-img exit. ENOSPC is a blocked host state;
    /// permission failures are stable host misconfiguration; everything else
    /// keeps its operation-specific classification.
    private func qemuImgFailure(
        output: String, context: String, fallback: (String) -> StorageBackendError
    ) -> StorageBackendError {
        if output.contains("No space left on device") {
            return .insufficientDiskSpace(
                "\(context) failed: no space left on device (storage path: \(volumeStoragePath)). "
                    + "Free up disk space or expand the volume storage filesystem. qemu-img output: \(output)")
        }
        if output.contains("Permission denied") {
            return .hostMisconfiguration(
                "\(context) failed: permission denied. Ensure the agent user can write the storage "
                    + "directories (default: \(volumeStoragePath)). qemu-img output: \(output)")
        }
        return fallback("\(context) failed: \(output)")
    }

    /// Reads `qemu-img info` for a volume or snapshot this backend owns, which
    /// may be open elsewhere.
    ///
    /// `format` is the one the file was created in, and is always passed with
    /// `-f`. Without it `qemu-img` works the format out from the file's first
    /// bytes, and a guest writes those of a raw volume: one qcow2 header later
    /// the volume would have a backing file anywhere on this host, and a clone
    /// or snapshot would copy it (STR-482). The same holds for the size, which
    /// the resize planner acts on.
    ///
    /// `-U` (force-share) is what makes that possible: a running QEMU holds a
    /// write lock on every image it has opened, and without `-U` this call
    /// fails outright (STR-193). Resize is where that bit: both the size probe
    /// and the grow precheck inspect the volume, so a grow against an attached
    /// volume died here — reported as `Volume info query failed` — instead of
    /// reaching the guard that decides online vs offline. Snapshot and clone
    /// run the same query, and would have failed identically had the control
    /// plane not refused those on an attached volume already.
    ///
    /// It belongs on this call and no other. `-U` is safe here precisely
    /// because inspection is read-only: the worst case is reading fields a
    /// concurrent writer is mid-update on. On a mutating invocation
    /// (`create`, `convert`, `resize`) the lock is doing real work — it is the
    /// only thing standing between us and rewriting qcow2 metadata underneath
    /// a live guest — so it must never be forced there.
    private func queryImageInfo(path: String, format: String) async throws -> QemuImgInfo {
        let result = try await runQemuImg(["info", "-U", "-f", format, "--output=json", path])
        if result.terminationStatus != 0 {
            throw StorageBackendError.infoFailed("qemu-img info failed: \(result.combinedOutput)")
        }
        return try JSONDecoder().decode(QemuImgInfo.self, from: result.standardOutput)
    }
}

// MARK: - Supporting Types

/// JSON structure from qemu-img info --output=json
private struct QemuImgInfo: Decodable {
    let filename: String
    let format: String
    let virtualSize: Int64
    let actualSize: Int64
    let dirty: Bool?
    let encrypted: Bool?
    let snapshots: [Snapshot]?
    struct Snapshot: Decodable {}
    let backingFilename: String?
    let backingFilenameFormat: String?

    enum CodingKeys: String, CodingKey {
        case filename
        case format
        case virtualSize = "virtual-size"
        case actualSize = "actual-size"
        case dirty = "dirty-flag"
        case encrypted
        case snapshots
        case backingFilename = "backing-filename"
        case backingFilenameFormat = "backing-filename-format"
    }
}
