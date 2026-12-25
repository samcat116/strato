import Crypto
import Foundation
import Logging
import StratoShared
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// An RBD client driver for a Ceph cluster operated outside Strato.
///
/// One instance is scoped to one project namespace and cephx credential. It
/// never starts or manages a Ceph daemon. All CLI calls use a generated config
/// plus a 0600 keyring file; key material is never placed in argv.
public actor CephRBDStorageBackend: CephStorageBackend {
    public static let defaultRBDPath = "/usr/bin/rbd"
    public static let defaultVirshPath = "/usr/bin/virsh"
    public static let defaultClientRoot = CephVolumeStorage.defaultClientRoot
    public static let imagePrefix = CephVolumeStorage.imagePrefix
    public static let snapshotPrefix = "strato-snapshot-"
    private static let importImagePrefix = "strato-import-"
    private static let cloneImagePrefix = "strato-clone-"
    private static let cloneMarkerImagePrefix = "strato-clone-marker-"
    /// The marker of a clone that is being removed. Once the clone is gone, only
    /// this name says that its source may still hold a snapshot for it.
    private static let releasedMarkerImagePrefix = "strato-released-marker-"
    private static let cloneSourceMetadataKey = "strato.clone-source-volume"
    private static let restoreMetadataKey = "strato.restored-generation"
    /// A deleted image whose clones still read from it. Nothing refers to it by
    /// name any more; the deletion of its last clone removes it.
    static let retiredImagePrefix = "strato-retired-"
    /// A clone with more ancestors than this becomes a full copy. Each one adds a
    /// lookup to reads of unchanged blocks, krbd stops at 16, and a chain of
    /// cloned and deleted volumes would keep every one of them in the pool.
    static let maximumAncestors = 5
    /// How large one file of an exported snapshot becomes. A host needs this much
    /// free space to export or import, and a failed transfer repeats this much.
    public static let exportPartBytes = 256 << 20
    /// How long `rbd export-diff` may look for changed blocks without finding one.
    private static let exportStallTimeout: Duration = .seconds(1800)
    /// The protected snapshot that an image base's clones are made from.
    static let imageBaseSnapshot = "strato-base"
    /// Format 2 clones give the clone and its parent `operations` features,
    /// which `validatedImageSize` refuses. A cluster chooses them by itself once
    /// `require-min-compat-client` is mimic or later.
    private static let cloneFormatArguments = ["--rbd-default-clone-format", "1"]

    private let logger: Logger
    private var configuration: CephVolumeStorage
    private let imageSource: (any ImageSource)?
    private let rbdPath: String
    private let virshPath: String
    private let qemuImgPath: String
    private let clientRoot: String
    /// Has room for whole disk images.
    private let scratchDirectory: URL
    private let exportPartBytes: Int
    private let runSubprocess: SubprocessRunner
    private var isPrepared = false
    private var isLibvirtSecretPrepared = false
    private var isRevoked = false
    private var activeOperations = 0
    /// The markers of the commands that are changing an image right now.
    private var runningMutations: Set<String> = []
    private var revocationWaiters: [CheckedContinuation<Void, Never>] = []
    /// Shared by the volumes that clone one image base at the same time, so
    /// that only one of them makes its snapshot.
    private var imageBasePreparations: [String: Task<Bool, any Error>] = [:]

    public init(
        logger: Logger,
        configuration: CephVolumeStorage,
        imageSource: (any ImageSource)? = nil,
        rbdPath: String = defaultRBDPath,
        virshPath: String = defaultVirshPath,
        qemuImgPath: String = FileSystemStorageBackend.defaultQemuImgPath,
        clientRoot: String = defaultClientRoot,
        scratchDirectory: URL = FileManager.default.temporaryDirectory,
        exportPartBytes: Int = CephRBDStorageBackend.exportPartBytes,
        runSubprocess: @escaping SubprocessRunner = SubprocessBudget.run
    ) {
        self.exportPartBytes = exportPartBytes
        self.logger = logger
        self.configuration = configuration
        self.imageSource = imageSource
        self.rbdPath = rbdPath
        self.virshPath = virshPath
        self.qemuImgPath = qemuImgPath
        self.clientRoot = clientRoot
        self.scratchDirectory = scratchDirectory
        self.runSubprocess = runSubprocess
    }

    public nonisolated static func imageName(volumeId: String) throws -> String {
        guard let id = UUID(uuidString: volumeId) else {
            throw StorageBackendError.createFailed("volume id '\(volumeId)' is not a UUID")
        }
        return CephVolumeStorage.imageName(volumeId: id)
    }

    public nonisolated static func snapshotName(snapshotId: String) throws -> String {
        guard let id = UUID(uuidString: snapshotId) else {
            throw StorageBackendError.snapshotFailed("snapshot id '\(snapshotId)' is not a UUID")
        }
        return snapshotPrefix + id.uuidString.lowercased()
    }

    public nonisolated static func clientDirectory(
        root: String = defaultClientRoot, clusterId: UUID, credentialId: UUID
    ) -> String {
        CephVolumeStorage.clientDirectory(
            root: root, clusterId: clusterId, credentialId: credentialId)
    }

    public nonisolated static func configPath(
        root: String = defaultClientRoot, clusterId: UUID, credentialId: UUID
    ) -> String {
        CephVolumeStorage.configPath(
            root: root, clusterId: clusterId, credentialId: credentialId)
    }

    public nonisolated static func keyringPath(
        root: String = defaultClientRoot, clusterId: UUID, credentialId: UUID
    ) -> String {
        "\(clientDirectory(root: root, clusterId: clusterId, credentialId: credentialId))/client.keyring"
    }

    public nonisolated static func validate(monEndpoint: String) -> Bool {
        guard monEndpoint.hasPrefix("v2:") else { return false }
        let address = String(monEndpoint.dropFirst(3))
        let host: Substring
        let port: Substring
        if address.hasPrefix("[") {
            guard let closing = address.firstIndex(of: "]"),
                address.index(after: closing) < address.endIndex,
                address[address.index(after: closing)] == ":"
            else { return false }
            host = address[address.index(after: address.startIndex)..<closing]
            port = address[address.index(closing, offsetBy: 2)...]
            guard host.contains(":"),
                host.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." || $0 == "%" })
            else { return false }
        } else {
            guard let separator = address.lastIndex(of: ":") else { return false }
            host = address[..<separator]
            port = address[address.index(after: separator)...]
            // IPv6 literals must be bracketed so the host/port split is
            // unambiguous and libvirt can render it faithfully.
            guard !host.contains(":"),
                host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" })
            else { return false }
        }
        guard !host.isEmpty, let number = UInt16(port), number > 0 else { return false }
        return true
    }

    /// Native librbd discard is a backend operation and does not depend on a
    /// host filesystem. cache=none/io_uring is deliberately not advertised:
    /// QEMU's RBD driver has its own asynchronous I/O path, and claiming the
    /// POSIX io_uring path without probing it would make domain creation fail.
    public func qemuBlockCapabilities(
        for attachment: DiskAttachment
    ) async -> StorageBlockDeviceCapabilities {
        guard case .rbd = attachment.value else { return .unsupported }
        return StorageBlockDeviceCapabilities(
            discardSupported: true,
            directIOSupported: false,
            directIOUnavailableReason:
                "native RBD does not use the probed POSIX cache-none/io_uring path")
    }

    public func createVolume(
        volumeId: String, sizeBytes: Int64, format: DiskFormat
    ) async throws -> DiskAttachment {
        try beginOperation()
        defer { endOperation() }
        try requireRaw(format)
        try await prepareClient()
        let attachment = try attachment(volumeId: volumeId)
        if try await inspectVolume(volumeId: volumeId) != nil { return attachment }
        let result = try await runRBD([
            "create", coordinate(for: attachment),
            "--size", Self.sizeArgument(bytes: sizeBytes),
            "--image-format", "2",
            "--image-feature", "layering",
            "--image-feature", "exclusive-lock",
        ])
        try requireSuccess(result, operation: "rbd create", error: StorageBackendError.createFailed)
        logger.info("Ceph RBD volume created", metadata: ["volumeId": .string(volumeId)])
        return attachment
    }

    public func createVolumeFromImage(
        volumeId: String, imageInfo: ImageInfo, format: DiskFormat, artifactKind: ArtifactKind
    ) async throws -> DiskAttachment {
        try beginOperation()
        defer { endOperation() }
        try requireRaw(format)
        guard let imageSource else { throw StorageBackendError.imageSourceUnavailable }
        try await prepareClient()
        let finalAttachment = try attachment(volumeId: volumeId)
        if try await inspectVolume(volumeId: volumeId) != nil { return finalAttachment }
        let staging = try attachment(
            image: Self.temporaryImageName(prefix: Self.importImagePrefix, volumeId: volumeId))
        try await removeImageIfPresent(staging, operation: "rbd import staging cleanup")
        let source = try await imageSource.localImagePath(for: imageInfo, kind: artifactKind)
        let imported: ImportedDiskImageValidation.PreparedImage
        do {
            imported = try ImportedDiskImageValidation.prepare(filePath: source, scratchDirectory: scratchDirectory)
        } catch {
            throw StorageBackendError.createFailed("Image import validation failed: \(error.localizedDescription)")
        }
        var retainSources = false
        defer { if !retainSources { imported.remove() } }
        let preparedSource: (path: String, temporaryDirectory: URL?)
        do { preparedSource = try await rawImportSource(from: imported.path) } catch {
            retainSources = SubprocessBudget.preserveStaging(after: error)
            throw error
        }
        defer {
            if !retainSources, let directory = preparedSource.temporaryDirectory {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        let result: ProcessResult
        do {
            result = try await runRBD([
                "import", preparedSource.path, coordinate(for: staging),
                "--image-format", "2",
                "--image-feature", "layering",
                "--image-feature", "exclusive-lock",
            ])
        } catch {
            retainSources = SubprocessBudget.preserveStaging(after: error)
            throw error
        }
        guard result.terminationStatus == 0 else {
            try? await removeImageIfPresent(staging, operation: "rbd import failure cleanup")
            throw sanitizedFailure(
                result, operation: "rbd import", error: StorageBackendError.createFailed)
        }
        try await publish(
            staging: staging, as: finalAttachment, operation: "rbd import publish",
            error: StorageBackendError.createFailed)
        logger.info("Image imported into Ceph RBD", metadata: ["volumeId": .string(volumeId)])
        return finalAttachment
    }

    public func cloneImageBase(
        baseVolumeId: String, targetVolumeId: String
    ) async throws -> DiskAttachment? {
        try beginOperation()
        defer { endOperation() }
        try await prepareClient()
        let target = try attachment(volumeId: targetVolumeId)
        if try await imageExists(target) { return target }
        let base = try attachment(volumeId: baseVolumeId)
        guard try await prepareImageBase(base) else { return nil }

        // Cloned under a staging name for the same reason an import is: a
        // client that dies halfway must not leave a partial image that
        // inventory reports as the volume.
        let staging = try attachment(
            image: Self.temporaryImageName(prefix: Self.importImagePrefix, volumeId: targetVolumeId))
        try await removeImageIfPresent(staging, operation: "rbd clone staging cleanup")
        let clone = try await runRBD(
            [
                "clone", "\(coordinate(for: base))@\(Self.imageBaseSnapshot)", coordinate(for: staging),
                "--image-feature", "layering",
                "--image-feature", "exclusive-lock",
            ] + Self.cloneFormatArguments)
        // The base can be retired between the check above and the clone.
        if clone.terminationStatus != 0, Self.isNotFound(clone) { return nil }
        try requireSuccess(clone, operation: "rbd clone", error: StorageBackendError.createFailed)
        try await publish(
            staging: staging, as: target, operation: "rbd clone publish",
            error: StorageBackendError.createFailed)
        logger.info(
            "Ceph RBD volume cloned from its image",
            metadata: ["volumeId": .string(targetVolumeId), "imageBaseId": .string(baseVolumeId)])
        return target
    }

    public func deleteVolume(volumeId: String) async throws {
        try beginOperation()
        defer { endOperation() }
        try await prepareClient()
        let final = try attachment(volumeId: volumeId)
        let importStaging = try attachment(
            image: Self.temporaryImageName(prefix: Self.importImagePrefix, volumeId: volumeId))
        let cloneStaging = try attachment(
            image: Self.temporaryImageName(prefix: Self.cloneImagePrefix, volumeId: volumeId))

        // A delete authorizes every deterministic image created on behalf of
        // this target, including work that crashed before the final `rbd mv`.
        // Remove the child first so its protected parent snapshot can then be
        // unprotected without a dependency.
        for image in [cloneStaging, importStaging] {
            try await purgeAndRemoveImage(image, operation: "rbd delete")
        }
        try await removeOrRetire(final, volumeId: volumeId)
        await removeUnusedRetiredImages()
        logger.info("Ceph RBD volume removed", metadata: ["volumeId": .string(volumeId)])
    }

    public func rejectVolume(volumeId: String) async throws {
        // Host-local admission never invokes this for Ceph, whose capacity is
        // cluster-owned. Keep the protocol operation safe and idempotent if a
        // caller does so anyway.
        try await deleteVolume(volumeId: volumeId)
    }

    public func resizeVolume(attachment: DiskAttachment, newSizeBytes: Int64) async throws {
        try beginOperation()
        defer { endOperation() }
        try validate(attachment: attachment)
        try await prepareClient()
        let result = try await runRBD([
            "resize", coordinate(for: attachment), "--size", Self.sizeArgument(bytes: newSizeBytes),
        ])
        try requireSuccess(result, operation: "rbd resize", error: StorageBackendError.resizeFailed)
    }

    public func createSnapshot(
        volumeId: String, snapshotId: String, attachment: DiskAttachment
    ) async throws -> String {
        try beginOperation()
        defer { endOperation() }
        try validate(attachment: attachment)
        try await prepareClient()
        let snapshot = try Self.snapshotName(snapshotId: snapshotId)
        let value = "\(coordinate(for: attachment))@\(snapshot)"
        if try await snapshotExists(snapshot, on: attachment) {
            return snapshotReference(snapshot, on: attachment)
        }
        let result = try await runRBD(["snap", "create", value])
        if result.terminationStatus != 0 {
            // A crash can occur after Ceph commits the deterministic snapshot
            // but before the agent persists SnapshotRecord. Re-read cluster
            // state so that replay converges even when the original command's
            // reply was lost or a concurrent retry observed EEXIST.
            guard try await snapshotExists(snapshot, on: attachment) else {
                throw sanitizedFailure(
                    result, operation: "rbd snap create", error: StorageBackendError.snapshotFailed)
            }
        }
        return snapshotReference(snapshot, on: attachment)
    }

    public func deleteSnapshot(volumeId: String, snapshotId: String) async throws {
        try beginOperation()
        defer { endOperation() }
        try await prepareClient()
        let disk = try attachment(volumeId: volumeId)
        let snapshot = try Self.snapshotName(snapshotId: snapshotId)
        let result = try await runRBD(["snap", "rm", "\(coordinate(for: disk))@\(snapshot)"])
        guard result.terminationStatus != 0 else { return }
        guard Self.isNotFound(result) else {
            throw sanitizedFailure(
                result, operation: "rbd snap rm", error: StorageBackendError.deleteFailed)
        }
        try await finishSnapshotRemoval(snapshot, of: disk)
    }

    /// Frees what a stopped `rbd snap rm` left.
    ///
    /// `rbd` first moves the snapshot to the image's trash and then frees its
    /// objects. If it stops in between, the name is gone but the space is not.
    private func finishSnapshotRemoval(_ snapshot: String, of image: DiskAttachment) async throws {
        for leftover in try await snapshots(of: image, includingTrash: true) ?? []
        where leftover.trashedName == snapshot {
            let remove = try await runRBD([
                "snap", "rm", "--snap-id", String(leftover.id), coordinate(for: image),
            ])
            guard remove.terminationStatus == 0 || Self.isNotFound(remove) else {
                throw sanitizedFailure(
                    remove, operation: "rbd snap rm", error: StorageBackendError.deleteFailed)
            }
        }
    }

    public func restoreSnapshot(
        volumeId: String, snapshotId: String, attachment: DiskAttachment, sizeBytes: Int64, generation: Int64
    ) async throws {
        try beginOperation()
        defer { endOperation() }
        try validate(attachment: attachment)
        guard image(of: attachment) == (try Self.imageName(volumeId: volumeId)) else {
            throw StorageBackendError.restoreFailed("the attachment does not match the requested volume")
        }
        try await prepareClient()
        guard try await recordedRestore(volumeId: volumeId, on: attachment) < generation else { return }
        let snapshot = try Self.snapshotName(snapshotId: snapshotId)
        guard let found = try await snapshots(of: attachment)?.first(where: { $0.name == snapshot }) else {
            throw StorageBackendError.restoreFailed("snapshot \(snapshotId) is not in the Ceph pool")
        }
        let coordinate = coordinate(for: attachment)
        // A rollback also takes back the size that the volume had.
        let rollback = try await runRBD(
            ["snap", "rollback", "--no-progress", "\(coordinate)@\(snapshot)"], budget: .imageWork(bytes: found.size))
        try requireSuccess(
            rollback, operation: "rbd snap rollback", error: StorageBackendError.restoreFailed)
        if found.size < sizeBytes {
            let resize = try await runRBD(["resize", coordinate, "--size", Self.sizeArgument(bytes: sizeBytes)])
            try requireSuccess(resize, operation: "rbd resize", error: StorageBackendError.restoreFailed)
        }
        let record = try await runRBD([
            "image-meta", "set", coordinate, Self.restoreMetadataKey, "\(volumeId.lowercased()) \(generation)",
        ])
        try requireSuccess(record, operation: "rbd restore record", error: StorageBackendError.restoreFailed)
    }

    public func exportSnapshot(
        volumeId: String, snapshotId: String, baseSnapshotId: String?,
        deliver: @escaping (_ path: String, _ number: Int) async throws -> Void
    ) async throws -> SnapshotExportResult {
        try beginOperation()
        defer { endOperation() }
        try await prepareClient()
        let disk = try attachment(volumeId: volumeId)
        let name = try Self.snapshotName(snapshotId: snapshotId)
        let snapshots = try await snapshots(of: disk) ?? []
        guard let snapshot = snapshots.first(where: { $0.name == name }) else {
            throw StorageBackendError.exportFailed("snapshot \(snapshotId) is not in the Ceph pool")
        }
        // `rbd` can only compare a snapshot with an earlier one, and two that
        // were asked for at the same time may have been taken in either order.
        let baseName = try baseSnapshotId.map(Self.snapshotName(snapshotId:))
        let base = snapshots.first { $0.name == baseName && $0.id < snapshot.id }

        let directory = try emptyStagingDirectory("strato-rbd-export-\(snapshotId.lowercased())")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let writer = RBDDiffPartWriter(directory: directory, partBytes: exportPartBytes, deliver: deliver)
        var reader = RBDDiffReader()
        let result = try await ProcessRunner.runReading(
            executableURL: URL(fileURLWithPath: rbdPath),
            arguments: clientArguments + ["export-diff", "--no-progress"]
                + (base.map { ["--from-snap", $0.name] } ?? [])
                + ["\(coordinate(for: disk))@\(name)", "-"],
            stallTimeout: Self.exportStallTimeout, chunkBytes: RBDDiff.maximumRecordBytes
        ) { chunk in
            // An export can take hours; a revoked key must not wait for it.
            try requireNotRevoked()
            reader.append(chunk)
            while let record = try reader.next() {
                switch record {
                case .size(let size): writer.setVolumeSize(size)
                case .data(let offset, let bytes): try await writer.write(bytes, at: offset)
                case .zero(let offset, let count): try await writer.zero(at: offset, count: count)
                case .end: break
                }
            }
        }
        try requireSuccess(result, operation: "rbd export-diff", error: StorageBackendError.exportFailed)
        guard reader.isComplete else {
            throw StorageBackendError.exportFailed("rbd export-diff stopped before the end")
        }
        try await writer.finish()
        return SnapshotExportResult(partCount: writer.partCount, incremental: base != nil)
    }

    public func createVolume(
        volumeId: String, format: DiskFormat, from export: ExportedSnapshotSource
    ) async throws -> DiskAttachment {
        try beginOperation()
        defer { endOperation() }
        try requireRaw(format)
        try await prepareClient()
        let target = try attachment(volumeId: volumeId)
        if try await inspectVolume(volumeId: volumeId) != nil { return target }
        let staging = try attachment(
            image: Self.temporaryImageName(prefix: Self.importImagePrefix, volumeId: volumeId))
        try await removeImageIfPresent(staging, operation: "rbd import staging cleanup")
        let created = try await runRBD([
            "create", coordinate(for: staging),
            "--size", Self.sizeArgument(bytes: export.volumeSizeBytes),
            "--image-format", "2",
            "--image-feature", "layering",
            "--image-feature", "exclusive-lock",
        ])
        try requireSuccess(created, operation: "rbd create", error: StorageBackendError.createFailed)

        let directory = try emptyStagingDirectory("strato-rbd-import-\(volumeId.lowercased())")
        var retainPart = false
        defer { if !retainPart { try? FileManager.default.removeItem(atPath: directory) } }
        do {
            for number in 0..<export.partCount {
                try requireNotRevoked()
                let part = "\(directory)/part"
                try await export.fetch(number, part)
                let applied = try await runRBD(
                    ["import-diff", "--no-progress", part, coordinate(for: staging)],
                    budget: .imageWork(bytes: SubprocessBudget.fileBytes(part)))
                try requireSuccess(applied, operation: "rbd import-diff", error: StorageBackendError.createFailed)
                try FileManager.default.removeItem(atPath: part)
            }
        } catch {
            retainPart = SubprocessBudget.preserveStaging(after: error)
            if !retainPart { try? await removeImageIfPresent(staging, operation: "rbd import failure cleanup") }
            throw error
        }
        try await publish(
            staging: staging, as: target, operation: "rbd import publish", error: StorageBackendError.createFailed)
        logger.info("Ceph RBD volume created from an exported snapshot", metadata: ["volumeId": .string(volumeId)])
        return target
    }

    /// Starts from an empty directory, because an agent that stopped halfway
    /// leaves its files behind.
    private func emptyStagingDirectory(_ name: String) throws -> String {
        let directory = scratchDirectory.appendingPathComponent(name, isDirectory: true).path
        if FileManager.default.fileExists(atPath: directory) { try FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    public func restoredGeneration(volumeId: String) async throws -> Int64 {
        try beginOperation()
        defer { endOperation() }
        try await prepareClient()
        return try await recordedRestore(volumeId: volumeId, on: try attachment(volumeId: volumeId))
    }

    /// The record names its volume, because `rbd clone` copies an image's
    /// metadata: without the name, a clone would take over its source's record.
    private func recordedRestore(volumeId: String, on image: DiskAttachment) async throws -> Int64 {
        let result = try await runRBD(["image-meta", "get", coordinate(for: image), Self.restoreMetadataKey])
        if result.terminationStatus != 0, Self.isMetadataMissing(result) { return 0 }
        try requireSuccess(result, operation: "rbd restore record", error: StorageBackendError.restoreFailed)
        let fields = (String(data: result.standardOutput, encoding: .utf8) ?? "")
            .split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, let generation = Int64(fields[1]) else {
            throw StorageBackendError.restoreFailed("the volume's restore record is unreadable")
        }
        return fields[0] == volumeId.lowercased() ? generation : 0
    }

    public func cloneVolume(
        sourceVolumeId: String, sourceAttachment: DiskAttachment, targetVolumeId: String
    ) async throws -> DiskAttachment {
        try beginOperation()
        defer { endOperation() }
        try validate(attachment: sourceAttachment)
        guard image(of: sourceAttachment) == (try Self.imageName(volumeId: sourceVolumeId)) else {
            throw StorageBackendError.cloneFailed(
                "source attachment does not match the requested source volume")
        }
        try await prepareClient()
        let target = try attachment(volumeId: targetVolumeId)
        let staging = try attachment(
            image: Self.temporaryImageName(
                prefix: Self.cloneImagePrefix, volumeId: targetVolumeId))
        let temporarySnapshot = try Self.temporaryImageName(
            prefix: Self.cloneImagePrefix, volumeId: targetVolumeId)
        let sourceSnapshot = "\(coordinate(for: sourceAttachment))@\(temporarySnapshot)"
        let marker = try attachment(
            image: Self.temporaryImageName(
                prefix: Self.cloneMarkerImagePrefix, volumeId: targetVolumeId))
        if try await imageExists(target) { return target }
        try await ensureCloneMarker(marker, sourceVolumeId: sourceVolumeId)
        if try await imageExists(staging) {
            try await finishClone(staging: staging, target: target, marker: marker, volumeId: targetVolumeId)
            return target
        }

        // A protected snapshot is the clone's parent for as long as the clone
        // exists. It freezes one moment even while a guest writes the source.
        // Only `rbd mv` publishes the final image name that targeted inventory
        // can report as present.
        if !(try await snapshotExists(temporarySnapshot, on: sourceAttachment)) {
            let create = try await runRBD(["snap", "create", sourceSnapshot])
            if create.terminationStatus != 0,
                !(try await snapshotExists(temporarySnapshot, on: sourceAttachment))
            {
                throw sanitizedFailure(
                    create, operation: "rbd clone snapshot",
                    error: StorageBackendError.cloneFailed)
            }
        }
        let protect = try await runRBD(["snap", "protect", sourceSnapshot])
        if protect.terminationStatus != 0, !Self.isAlreadyProtected(protect) {
            throw sanitizedFailure(
                protect, operation: "rbd snap protect", error: StorageBackendError.cloneFailed)
        }
        let clone = try await runRBD(
            [
                "clone", sourceSnapshot, coordinate(for: staging),
                "--image-feature", "layering",
                "--image-feature", "exclusive-lock",
            ] + Self.cloneFormatArguments)
        if clone.terminationStatus != 0, !(try await imageExists(staging)) {
            throw sanitizedFailure(
                clone, operation: "rbd clone", error: StorageBackendError.cloneFailed)
        }
        try await finishClone(staging: staging, target: target, marker: marker, volumeId: targetVolumeId)
        return target
    }

    public func volumeInfo(attachment: DiskAttachment) async throws -> VolumeInfoResult {
        try beginOperation()
        defer { endOperation() }
        try validate(attachment: attachment)
        try await prepareClient()
        let result = try await runRBD(["info", "--format", "json", coordinate(for: attachment)])
        try requireSuccess(result, operation: "rbd info", error: StorageBackendError.infoFailed)
        let size = try validatedImageSize(result.standardOutput)
        return VolumeInfoResult(
            actualSize: size, virtualSize: size, format: DiskFormat.raw.protocolValue,
            dirty: false, encrypted: false)
    }

    public func inspectVolume(volumeId: String) async throws -> DiskAttachment? {
        try beginOperation()
        defer { endOperation() }
        try await prepareClient()
        let disk = try attachment(volumeId: volumeId)
        return try await imageExists(disk) ? disk : nil
    }

    public func listVolumes() async throws -> [String: DiskAttachment] {
        try beginOperation()
        defer { endOperation() }
        try await prepareClient()
        var volumes: [String: DiskAttachment] = [:]
        for name in try await imageNames() where name.hasPrefix(Self.imagePrefix) {
            let suffix = String(name.dropFirst(Self.imagePrefix.count))
            guard let id = UUID(uuidString: suffix) else { continue }
            volumes[id.uuidString] = try attachment(image: name)
        }
        return volumes
    }

    // MARK: - Client material

    private func prepareClient() async throws {
        try requireNotRevoked()
        guard !isPrepared else { return }
        try validateConfiguration()

        let configPath = Self.configPath(
            root: clientRoot, clusterId: validatedProtocolUUID(configuration.clusterID),
            credentialId: validatedProtocolUUID(configuration.credentialID))
        let keyringPath = Self.keyringPath(
            root: clientRoot, clusterId: validatedProtocolUUID(configuration.clusterID),
            credentialId: validatedProtocolUUID(configuration.credentialID))
        let writer = DurableFileWriter()
        // Ceph rejects a client file whose last line has no newline.
        for (contents, path) in [(renderConfig(), configPath), (configuration.keyring, keyringPath)] {
            let terminated = contents.hasSuffix("\n") ? contents : contents + "\n"
            try writer.write(Data(terminated.utf8), to: path, permissions: 0o600)
        }

        // Per-call destinations will never be reused. Reclaim only interrupted
        // staging, not published inputs still needed by another pool's reader.
        let directory = (configPath as NSString).deletingLastPathComponent
        let descriptor = try OwnedFileCleanup.lockDirectory(directory)
        defer { _ = close(descriptor) }
        try OwnedFileCleanup.removeFiles(in: directory, descriptor: descriptor) {
            Self.isSecretValueFile($0, stagingOnly: true)
        }

        isPrepared = true
    }

    nonisolated static func isSecretValueFile(_ name: String, stagingOnly: Bool = false) -> Bool {
        let prefix = "libvirt-secret.value."
        guard name.hasPrefix(prefix) else { return false }
        let suffix = String(name.dropFirst(prefix.count))
        if OwnedFileCleanup.isUUID(suffix) { return !stagingOnly }
        let components = suffix.components(separatedBy: ".tmp.")
        return components.count == 2 && components.allSatisfy(OwnedFileCleanup.isUUID)
    }

    public func prepareAttachmentForQEMU(_ attachment: DiskAttachment) async throws {
        try beginOperation()
        defer { endOperation() }
        try validate(attachment: attachment)
        try await prepareClient()
        guard !isLibvirtSecretPrepared else { return }
        let configPath = Self.configPath(
            root: clientRoot, clusterId: validatedProtocolUUID(configuration.clusterID),
            credentialId: validatedProtocolUUID(configuration.credentialID))
        let directory = (configPath as NSString).deletingLastPathComponent
        let secretXMLPath = "\(directory)/libvirt-secret.xml"
        // Per-call ownership also isolates actor reentrancy and different pools
        // sharing this credential: cleanup cannot remove another virsh input.
        let secretValuePath = "\(directory)/libvirt-secret.value.\(UUID().uuidString)"
        let writer = DurableFileWriter()

        // Libvirt needs only the cephx key value, not the whole keyring. Parse
        // it into a protected file because `--file` is the only safe virsh
        // interface: the key never appears in argv or a process listing. A
        // cephx key is base64 already, which is what virsh expects by default.
        let secretValue = try Self.parseKey(
            from: configuration.keyring, expectedClientName: configuration.clientName)
        try writer.write(Data(secretValue.utf8), to: secretValuePath, permissions: 0o600)
        var retainSecretInput = false
        defer { if !retainSecretInput { try? FileManager.default.removeItem(atPath: secretValuePath) } }
        let usage =
            "strato-ceph-\(configuration.clusterID.lowercased())-\(configuration.credentialID.lowercased())"
        let xml = """
            <secret ephemeral='no' private='yes'>
              <uuid>\(configuration.credentialID.lowercased())</uuid>
              <description>Strato Ceph client credential</description>
              <usage type='ceph'><name>\(usage)</name></usage>
            </secret>
            """
        try writer.write(Data(xml.utf8), to: secretXMLPath, permissions: 0o600)

        let define = try await runCommand(
            URL(fileURLWithPath: virshPath), ["secret-define", "--file", secretXMLPath])
        try requireNotRevoked()
        try requireSuccess(
            define, operation: "virsh secret-define", error: StorageBackendError.hostMisconfiguration)
        let set: ProcessResult
        do {
            set = try await runCommand(
                URL(fileURLWithPath: virshPath),
                [
                    "secret-set-value", "--secret", configuration.credentialID.lowercased(),
                    "--file", secretValuePath,
                ])
        } catch {
            retainSecretInput = SubprocessBudget.preserveStaging(after: error)
            throw error
        }
        try requireNotRevoked()
        try requireSuccess(
            set, operation: "virsh secret-set-value", error: StorageBackendError.hostMisconfiguration)
        isLibvirtSecretPrepared = true
    }

    /// Permanently invalidates this cached actor. The credential is blanked
    /// immediately, new calls fail at `beginOperation`, and cleanup waits until
    /// any operation that yielded before invalidation has observed the flag and
    /// unwound. That barrier prevents a late `prepareClient` or libvirt command
    /// from recreating material after the registry removes it.
    public func invalidateForCredentialRevocation() async {
        guard !isRevoked else {
            if activeOperations > 0 {
                await withCheckedContinuation { revocationWaiters.append($0) }
            }
            return
        }
        isRevoked = true
        configuration = CephVolumeStorage(
            clusterId: validatedProtocolUUID(configuration.clusterID),
            fsid: configuration.fsid,
            pool: configuration.pool,
            namespace: configuration.namespace,
            clientName: configuration.clientName,
            monEndpoints: configuration.monEndpoints.values,
            credentialId: validatedProtocolUUID(configuration.credentialID),
            keyring: "",
            messengerMode: configuration.messengerMode)
        guard activeOperations > 0 else { return }
        await withCheckedContinuation { revocationWaiters.append($0) }
    }

    public nonisolated static func sizeArgument(bytes: Int64) -> String {
        let mebibyte: Int64 = 1024 * 1024
        let positive = max(1, bytes)
        let mebibytes = positive / mebibyte + (positive % mebibyte == 0 ? 0 : 1)
        return "\(mebibytes)M"
    }

    public nonisolated static func parseKey(
        from keyring: String, expectedClientName: String
    ) throws -> String {
        var section: String?
        var matches: [String] = []
        for rawLine in keyring.split(whereSeparator: \Character.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast())
                continue
            }
            guard section == expectedClientName,
                let separator = line.firstIndex(of: "=")
            else { continue }
            let name = line[..<separator].trimmingCharacters(in: .whitespaces)
            guard name == "key" else { continue }
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { matches.append(value) }
        }
        guard matches.count == 1, let key = matches.first else {
            throw StorageBackendError.hostMisconfiguration(
                "Ceph keyring must contain exactly one non-empty 'key = …' entry in [\(expectedClientName)]")
        }
        return key
    }

    private func validateConfiguration() throws {
        try configuration.validateProtocol()
        guard configuration.messengerMode == .secure else {
            throw StorageBackendError.hostMisconfiguration("Ceph messenger mode must be secure")
        }
        guard UUID(uuidString: configuration.fsid) != nil else {
            throw StorageBackendError.hostMisconfiguration("Ceph FSID is not a UUID")
        }
        guard Self.isSafeName(configuration.pool),
            Self.isSafeName(configuration.namespace),
            configuration.clientName.hasPrefix("client."),
            Self.isSafeName(configuration.clientName)
        else {
            throw StorageBackendError.hostMisconfiguration(
                "Ceph pool, namespace, and client name must be non-empty")
        }
        guard !configuration.monEndpoints.values.isEmpty,
            configuration.monEndpoints.values.allSatisfy(Self.validate(monEndpoint:))
        else {
            throw StorageBackendError.hostMisconfiguration(
                "Ceph monitor endpoints must be explicit v2 host:port values; bracket IPv6 literals")
        }
    }

    private nonisolated static func isSafeName(_ value: String) -> Bool {
        !value.isEmpty
            && !value.contains("/")
            && value.allSatisfy { !$0.isWhitespace && !$0.isNewline && $0 != "," && $0 != "=" }
    }

    private func renderConfig() -> String {
        let monitorVectors = configuration.monEndpoints.values
            .map { "[\($0)]" }
            .joined(separator: ",")
        return """
            [global]
            fsid = \(configuration.fsid)
            mon_host = \(monitorVectors)
            ms_client_mode = secure
            ms_mon_client_mode = secure
            auth_client_required = cephx
            keyring = \(Self.keyringPath(root: clientRoot, clusterId: validatedProtocolUUID(configuration.clusterID), credentialId: validatedProtocolUUID(configuration.credentialID)))
            """
    }

    private var clientArguments: [String] {
        [
            "--conf",
            Self.configPath(
                root: clientRoot, clusterId: validatedProtocolUUID(configuration.clusterID),
                credentialId: validatedProtocolUUID(configuration.credentialID)),
            "--name", configuration.clientName,
            "--keyring",
            Self.keyringPath(
                root: clientRoot, clusterId: validatedProtocolUUID(configuration.clusterID),
                credentialId: validatedProtocolUUID(configuration.credentialID)),
        ]
    }

    private func runRBD(_ arguments: [String], budget: SubprocessBudget? = nil) async throws -> ProcessResult {
        try requireNotRevoked()
        let directory = Self.clientDirectory(
            root: clientRoot, clusterId: validatedProtocolUUID(configuration.clusterID),
            credentialId: validatedProtocolUUID(configuration.credentialID))
        // Scope retry refusals to the images this command touches, including
        // both coordinates of clone/move. A hung image must not block other
        // volumes or add synchronized staging writes to read-only inventory.
        // A clone only reads its source snapshot, so volumes can be cloned
        // from one image at the same time.
        let coordinates = Set(
            arguments.filter { $0.hasPrefix(configuration.pool + "/") }
                .filter { arguments.first != "clone" || !$0.contains("@") }
                .map { String($0.split(separator: "@", maxSplits: 1)[0]) })
        let markers = coordinates.map { coordinate in
            let digest = SHA256.hash(data: Data(coordinate.utf8)).map { String(format: "%02x", $0) }.joined()
            return directory + "/.rbd-building-" + digest
        }
        let mutates =
            arguments.first != "info" && arguments.first != "ls"
            && ![["snap", "ls"], ["image-meta", "get"]].contains(Array(arguments.prefix(2)))
        for marker in markers where FileManager.default.fileExists(atPath: marker) {
            // A rollback can take minutes. Until it ends, this host still has
            // to read the volume to report its inventory.
            if !mutates, runningMutations.contains(marker) { continue }
            throw SubprocessStagingBlockedError(path: marker)
        }
        let ownedMarkers = mutates ? markers : []
        runningMutations.formUnion(ownedMarkers)
        defer { runningMutations.subtract(ownedMarkers) }
        do {
            // Remote mutation can outlive the local child. Persist before
            // spawn so neither a crash nor a timeout authorizes staging reuse.
            for marker in ownedMarkers {
                try DurableFileWriter().write(Data(), to: marker, permissions: 0o600)
            }
            let result = try await runCommand(
                URL(fileURLWithPath: rbdPath), clientArguments + arguments, budget: budget)
            for marker in ownedMarkers { try FileManager.default.removeItem(atPath: marker) }
            try requireNotRevoked()
            return result
        } catch {
            if !SubprocessBudget.preserveStaging(after: error) {
                for marker in ownedMarkers { try? FileManager.default.removeItem(atPath: marker) }
            }
            throw error
        }
    }

    private func rawImportSource(
        from source: String
    ) async throws -> (path: String, temporaryDirectory: URL?) {
        let info = try await runCommand(
            URL(fileURLWithPath: qemuImgPath), ["info", "--output=json", source])
        try requireNotRevoked()
        guard info.terminationStatus == 0 else {
            throw StorageBackendError.createFailed(
                "qemu-img info exited with status \(info.terminationStatus)")
        }
        guard let object = try? JSONSerialization.jsonObject(with: info.standardOutput) as? [String: Any],
            let format = object["format"] as? String
        else {
            throw StorageBackendError.createFailed("qemu-img info returned malformed JSON")
        }
        guard format != DiskFormat.raw.protocolValue else { return (source, nil) }

        let directory =
            scratchDirectory
            .appendingPathComponent("strato-rbd-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let converted = directory.appendingPathComponent("image.raw").path
        do {
            let conversion = try await runCommand(
                URL(fileURLWithPath: qemuImgPath),
                ["convert", "-f", format, "-O", DiskFormat.raw.protocolValue, source, converted],
                budget: .imageWork(bytes: (object["virtual-size"] as? NSNumber)?.int64Value))
            try requireNotRevoked()
            guard conversion.terminationStatus == 0 else {
                throw StorageBackendError.createFailed(
                    "qemu-img convert exited with status \(conversion.terminationStatus)")
            }
            return (converted, directory)
        } catch {
            if !SubprocessBudget.preserveStaging(after: error) { try? FileManager.default.removeItem(at: directory) }
            throw error
        }
    }

    private func attachment(volumeId: String) throws -> DiskAttachment {
        try attachment(image: Self.imageName(volumeId: volumeId))
    }

    private nonisolated static func temporaryImageName(
        prefix: String, volumeId: String
    ) throws -> String {
        guard let id = UUID(uuidString: volumeId) else {
            throw StorageBackendError.createFailed("volume id '\(volumeId)' is not a UUID")
        }
        return prefix + id.uuidString.lowercased()
    }

    private func attachment(image: String) throws -> DiskAttachment {
        .rbd(
            pool: configuration.pool,
            image: image,
            namespace: configuration.namespace,
            user: cephUser,
            monEndpoints: configuration.monEndpoints.values,
            clusterId: validatedProtocolUUID(configuration.clusterID),
            credentialId: validatedProtocolUUID(configuration.credentialID),
            configPath: Self.configPath(
                root: clientRoot, clusterId: validatedProtocolUUID(configuration.clusterID),
                credentialId: validatedProtocolUUID(configuration.credentialID)))
    }

    private var cephUser: String {
        configuration.clientName.hasPrefix("client.")
            ? String(configuration.clientName.dropFirst("client.".count))
            : configuration.clientName
    }

    /// The namespace is part of the coordinate because `rbd import` knows no
    /// `--namespace`, and `rbd clone` applies it to the source alone.
    private func coordinate(for attachment: DiskAttachment) -> String {
        "\(configuration.pool)/\(configuration.namespace)/\(image(of: attachment))"
    }

    private func imageExists(_ attachment: DiskAttachment) async throws -> Bool {
        let result = try await runRBD([
            "info", "--format", "json", coordinate(for: attachment),
        ])
        if result.terminationStatus == 0 {
            _ = try validatedImageSize(result.standardOutput)
            return true
        }
        if Self.isNotFound(result) { return false }
        throw sanitizedFailure(
            result, operation: "rbd info", error: StorageBackendError.infoFailed)
    }

    private func removeImageIfPresent(
        _ attachment: DiskAttachment, operation: String
    ) async throws {
        let result = try await runRBD(["rm", coordinate(for: attachment)])
        guard result.terminationStatus == 0 || Self.isNotFound(result) else {
            throw sanitizedFailure(
                result, operation: operation, error: StorageBackendError.createFailed)
        }
    }

    // MARK: - Image bases and retired images

    /// Makes sure that the base has its protected snapshot. False when the base
    /// itself is not in the pool. A base's bytes never change after `rbd mv`
    /// publishes it, so the first client that needs the snapshot can make it.
    private func prepareImageBase(_ base: DiskAttachment) async throws -> Bool {
        let coordinate = coordinate(for: base)
        if let running = imageBasePreparations[coordinate] { return try await running.value }
        let preparation = Task { try await makeImageBaseSnapshot(base) }
        imageBasePreparations[coordinate] = preparation
        defer { imageBasePreparations[coordinate] = nil }
        return try await preparation.value
    }

    private func makeImageBaseSnapshot(_ base: DiskAttachment) async throws -> Bool {
        let snapshot = "\(coordinate(for: base))@\(Self.imageBaseSnapshot)"
        guard let existing = try await snapshots(of: base) else { return false }
        let recorded = existing.first { $0.name == Self.imageBaseSnapshot }
        if recorded?.isProtected == true { return true }
        if recorded == nil {
            let create = try await runRBD(["snap", "create", snapshot])
            // Another host may have made it since the listing.
            if create.terminationStatus != 0,
                try await snapshots(of: base)?.contains(where: { $0.name == Self.imageBaseSnapshot }) != true
            {
                throw sanitizedFailure(
                    create, operation: "rbd image base snapshot", error: StorageBackendError.createFailed)
            }
        }
        let protect = try await runRBD(["snap", "protect", snapshot])
        guard protect.terminationStatus == 0 || Self.isAlreadyProtected(protect) else {
            throw sanitizedFailure(
                protect, operation: "rbd snap protect", error: StorageBackendError.createFailed)
        }
        return true
    }

    /// Deletes a volume's image, or renames it when clones still read from it.
    ///
    /// RBD refuses to delete a clone's parent. Refusing here too would tie an
    /// image's lifetime to that of every volume made from it, and `rbd flatten`
    /// would copy the whole image into each of them. Clones refer to their
    /// parent by id, so they keep working after the rename.
    private func removeOrRetire(_ image: DiskAttachment, volumeId: String) async throws {
        guard try await removeUnusedSnapshots(of: image) else {
            let retiredName = try Self.temporaryImageName(prefix: Self.retiredImagePrefix, volumeId: volumeId)
            let retired = try attachment(image: retiredName)
            let rename = try await runRBD(["mv", coordinate(for: image), coordinate(for: retired)])
            try requireSuccess(rename, operation: "rbd retire", error: StorageBackendError.deleteFailed)
            logger.info(
                "Ceph RBD image still has clones; it is removed with the last one",
                metadata: ["image": .string(retiredName)])
            return
        }
        try await removeCloneAndReleaseSource(image, volumeId: volumeId, operation: "rbd delete")
    }

    /// Removes an image that nothing reads from, and then the snapshot that it
    /// was cloned from, if any.
    ///
    /// RBD can't do both at once. The marker gets its other name first, so that
    /// any later deletion finds and finishes what this one leaves.
    private func removeCloneAndReleaseSource(
        _ image: DiskAttachment, volumeId: String, operation: String
    ) async throws {
        let marker = try attachment(
            image: Self.temporaryImageName(prefix: Self.cloneMarkerImagePrefix, volumeId: volumeId))
        let released = try attachment(
            image: Self.temporaryImageName(prefix: Self.releasedMarkerImagePrefix, volumeId: volumeId))
        let rename = try await runRBD(["mv", coordinate(for: marker), coordinate(for: released)])
        // Only volumes that were cloned from a volume have a marker.
        guard rename.terminationStatus == 0 || Self.isNotFound(rename) else {
            throw sanitizedFailure(
                rename, operation: "rbd clone marker rename", error: StorageBackendError.deleteFailed)
        }
        try await purgeAndRemoveImage(image, operation: operation)
        try await releaseCloneSource(marker: released, volumeId: volumeId)
    }

    /// Removes the snapshots that no clone reads from, so that a retired image
    /// keeps no more than its clones need. False when any snapshot is left.
    private func removeUnusedSnapshots(of image: DiskAttachment) async throws -> Bool {
        var isEmpty = true
        for snapshot in try await snapshots(of: image) ?? [] {
            let coordinate = "\(coordinate(for: image))@\(snapshot.name)"
            if snapshot.isProtected {
                let unprotect = try await runRBD(["snap", "unprotect", coordinate])
                if Self.isBusy(unprotect) {
                    isEmpty = false
                    continue
                }
                guard unprotect.terminationStatus == 0 || Self.isNotProtected(unprotect) || Self.isNotFound(unprotect)
                else {
                    throw sanitizedFailure(
                        unprotect, operation: "rbd snap unprotect", error: StorageBackendError.deleteFailed)
                }
            }
            let remove = try await runRBD(["snap", "rm", coordinate])
            guard remove.terminationStatus == 0 || Self.isNotFound(remove) else {
                throw sanitizedFailure(remove, operation: "rbd snap rm", error: StorageBackendError.deleteFailed)
            }
        }
        return isEmpty
    }

    /// Removes the retired images whose last clone is gone.
    ///
    /// Every deletion checks all of them, so an image that a crashed or
    /// concurrent client left behind goes with the next one. The deletion that
    /// calls this has already succeeded, so nothing here can fail it.
    private func removeUnusedRetiredImages() async {
        do {
            // A client that stopped halfway left these.
            for name in try await imageNames() where name.hasPrefix(Self.releasedMarkerImagePrefix) {
                do {
                    try await releaseCloneSource(
                        marker: attachment(image: name),
                        volumeId: String(name.dropFirst(Self.releasedMarkerImagePrefix.count)))
                } catch {
                    logger.debug(
                        "Could not remove a deleted clone's snapshot; the next deletion tries again",
                        metadata: ["image": .string(name), "error": .string(error.localizedDescription)])
                }
            }
            // Removing one can free the image that it was cloned from.
            var removedAny = true
            while removedAny {
                removedAny = false
                for name in try await imageNames() where name.hasPrefix(Self.retiredImagePrefix) {
                    do {
                        if try await removeRetiredImage(name) { removedAny = true }
                    } catch {
                        logger.debug(
                            "Could not remove a retired Ceph RBD image; the next deletion tries again",
                            metadata: ["image": .string(name), "error": .string(error.localizedDescription)])
                    }
                }
            }
        } catch {
            logger.debug(
                "Could not list retired Ceph RBD images; the next deletion tries again",
                metadata: ["error": .string(error.localizedDescription)])
        }
    }

    private func removeRetiredImage(_ name: String) async throws -> Bool {
        let image = try attachment(image: name)
        guard try await removeUnusedSnapshots(of: image) else { return false }
        let volumeId = String(name.dropFirst(Self.retiredImagePrefix.count))
        try await removeCloneAndReleaseSource(image, volumeId: volumeId, operation: "rbd retired image delete")
        logger.info("Retired Ceph RBD image removed", metadata: ["image": .string(name)])
        return true
    }

    /// Drops the snapshot that a clone was made from and no longer needs, and
    /// then the marker that names its source.
    private func releaseCloneSource(marker: DiskAttachment, volumeId: String) async throws {
        if let sourceId = try await cloneSourceVolumeId(from: marker) {
            // A source that was deleted has another name by now, and the sweep
            // of retired images takes its snapshots.
            let source = try attachment(volumeId: sourceId.uuidString)
            let snapshot = try Self.temporaryImageName(prefix: Self.cloneImagePrefix, volumeId: volumeId)
            try await removeCloneSnapshot("\(coordinate(for: source))@\(snapshot)")
        }
        try await purgeAndRemoveImage(marker, operation: "rbd clone marker delete")
    }

    private func imageNames() async throws -> [String] {
        let result = try await runRBD(["ls", "--format", "json", "\(configuration.pool)/\(configuration.namespace)"])
        try requireSuccess(result, operation: "rbd ls", error: StorageBackendError.infoFailed)
        guard let names = try? JSONDecoder().decode([String].self, from: result.standardOutput) else {
            throw StorageBackendError.infoFailed("rbd ls returned malformed JSON")
        }
        return names
    }

    private func publish(
        staging: DiskAttachment, as target: DiskAttachment, operation: String,
        error: (String) -> StorageBackendError
    ) async throws {
        let result = try await runRBD([
            "mv", coordinate(for: staging), coordinate(for: target),
        ])
        if result.terminationStatus != 0, !(try await imageExists(target)) {
            throw sanitizedFailure(result, operation: operation, error: error)
        }
    }

    private func finishClone(
        staging: DiskAttachment, target: DiskAttachment, marker: DiskAttachment, volumeId: String
    ) async throws {
        let ancestors = try await ancestorCount(of: staging)
        let needsFlattening = ancestors > Self.maximumAncestors
        if needsFlattening {
            try await flatten(staging, allowingAlreadyFlat: true)
        }
        if needsFlattening || ancestors == 0 {
            // A full copy doesn't read through the source's snapshot, which would
            // only keep old data. This comes before the volume appears, because
            // a clone that is cut short here is tried again. Then it has no
            // ancestors any more.
            try await releaseCloneSource(marker: marker, volumeId: volumeId)
        }
        try await publish(
            staging: staging, as: target, operation: "rbd clone publish",
            error: StorageBackendError.cloneFailed)
    }

    /// How many images this one reads through, counted up to one past the limit.
    private func ancestorCount(of image: DiskAttachment) async throws -> Int {
        struct Info: Decodable {
            struct Parent: Decodable { let image: String }
            let parent: Parent?
        }
        var (count, current) = (0, image)
        while count <= Self.maximumAncestors {
            let result = try await runRBD(["info", "--format", "json", coordinate(for: current)])
            try requireSuccess(result, operation: "rbd info", error: StorageBackendError.cloneFailed)
            guard let info = try? JSONDecoder().decode(Info.self, from: result.standardOutput) else {
                throw StorageBackendError.cloneFailed("rbd info returned malformed JSON")
            }
            guard let parent = info.parent else { break }
            // Clones never leave their namespace, so the name is enough.
            current = try attachment(image: parent.image)
            count += 1
        }
        return count
    }

    /// Writes the source identity into a target-derived RBD marker before
    /// creating the protected source snapshot. A later delete knows only the
    /// target id; this marker lets it clean that exact source snapshot without
    /// a namespace-wide scan, even after an agent crash or host move. It stays
    /// for as long as the clone reads through that snapshot.
    private func ensureCloneMarker(
        _ marker: DiskAttachment, sourceVolumeId: String
    ) async throws {
        if !(try await imageExists(marker)) {
            let create = try await runRBD([
                "create", coordinate(for: marker),
                "--size", "1M",
                "--image-format", "2",
                "--image-feature", "layering",
                "--image-feature", "exclusive-lock",
            ])
            if create.terminationStatus != 0, !(try await imageExists(marker)) {
                throw sanitizedFailure(
                    create, operation: "rbd clone marker create",
                    error: StorageBackendError.cloneFailed)
            }
        }
        if let recorded = try await cloneSourceVolumeId(from: marker) {
            guard recorded == UUID(uuidString: sourceVolumeId) else {
                throw StorageBackendError.cloneFailed(
                    "clone marker belongs to a different source volume")
            }
            return
        }
        guard let sourceId = UUID(uuidString: sourceVolumeId) else {
            throw StorageBackendError.cloneFailed("source volume id is not a UUID")
        }
        let set = try await runRBD([
            "image-meta", "set", coordinate(for: marker), Self.cloneSourceMetadataKey,
            sourceId.uuidString.lowercased(),
        ])
        try requireSuccess(
            set, operation: "rbd clone marker metadata",
            error: StorageBackendError.cloneFailed)
    }

    private func cloneSourceVolumeId(from marker: DiskAttachment) async throws -> UUID? {
        guard try await imageExists(marker) else { return nil }
        let result = try await runRBD([
            "image-meta", "get", coordinate(for: marker), Self.cloneSourceMetadataKey,
        ])
        if result.terminationStatus != 0, Self.isMetadataMissing(result) { return nil }
        try requireSuccess(
            result, operation: "rbd clone marker read",
            error: StorageBackendError.deleteFailed)
        let value = String(data: result.standardOutput, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value, let id = UUID(uuidString: value) else {
            throw StorageBackendError.deleteFailed("rbd clone marker contains an invalid source id")
        }
        return id
    }

    private func purgeAndRemoveImage(
        _ attachment: DiskAttachment, operation: String
    ) async throws {
        let purge = try await runRBD(["snap", "purge", coordinate(for: attachment)])
        if purge.terminationStatus != 0, !Self.isNotFound(purge) {
            throw sanitizedFailure(
                purge, operation: "\(operation) snapshot purge",
                error: StorageBackendError.deleteFailed)
        }
        let remove = try await runRBD(["rm", coordinate(for: attachment)])
        if remove.terminationStatus != 0, !Self.isNotFound(remove) {
            throw sanitizedFailure(
                remove, operation: operation, error: StorageBackendError.deleteFailed)
        }
    }

    private func flatten(
        _ attachment: DiskAttachment, allowingAlreadyFlat: Bool
    ) async throws {
        let result = try await runRBD(["flatten", coordinate(for: attachment)])
        guard
            result.terminationStatus == 0
                || (allowingAlreadyFlat && Self.isAlreadyFlat(result))
        else {
            throw sanitizedFailure(
                result, operation: "rbd flatten", error: StorageBackendError.cloneFailed)
        }
    }

    private func removeCloneSnapshot(_ sourceSnapshot: String) async throws {
        let unprotect = try await runRBD(["snap", "unprotect", sourceSnapshot])
        guard
            unprotect.terminationStatus == 0
                || Self.isNotFound(unprotect)
                || Self.isNotProtected(unprotect)
        else {
            throw sanitizedFailure(
                unprotect, operation: "rbd snap unprotect",
                error: StorageBackendError.cloneFailed)
        }
        let remove = try await runRBD(["snap", "rm", sourceSnapshot])
        guard remove.terminationStatus == 0 || Self.isNotFound(remove) else {
            throw sanitizedFailure(
                remove, operation: "rbd clone snapshot cleanup",
                error: StorageBackendError.cloneFailed)
        }
    }

    private struct SnapshotListing: Decodable {
        struct Namespace: Decodable {
            let type: String
            let original_name: String?
        }

        /// Counts up with every snapshot in the pool.
        let id: Int64
        let name: String
        let size: Int64
        /// `rbd` prints the string "true" or "false".
        let protected: String?

        /// Listed only together with the trash.
        let namespace: Namespace?

        var isProtected: Bool { protected == "true" }
        /// The name that a snapshot in the trash had before.
        var trashedName: String? { namespace?.type == "trash" ? namespace?.original_name : nil }
    }

    /// Nil when the image does not exist.
    private func snapshots(
        of image: DiskAttachment, includingTrash: Bool = false
    ) async throws -> [SnapshotListing]? {
        let result = try await runRBD(
            ["snap", "ls", coordinate(for: image), "--format", "json"] + (includingTrash ? ["--all"] : []))
        if result.terminationStatus != 0, Self.isNotFound(result) { return nil }
        try requireSuccess(
            result, operation: "rbd snap ls", error: StorageBackendError.snapshotFailed)
        guard let snapshots = try? JSONDecoder().decode([SnapshotListing].self, from: result.standardOutput)
        else {
            throw StorageBackendError.snapshotFailed("rbd snap ls returned malformed JSON")
        }
        return snapshots
    }

    private func snapshotExists(
        _ snapshot: String, on attachment: DiskAttachment
    ) async throws -> Bool {
        guard let snapshots = try await snapshots(of: attachment) else {
            throw StorageBackendError.snapshotFailed("rbd snap ls found no image")
        }
        return snapshots.contains { $0.name == snapshot }
    }

    private func snapshotReference(
        _ snapshot: String, on attachment: DiskAttachment
    ) -> String {
        "rbd://\(configuration.pool)/\(configuration.namespace)/\(image(of: attachment))@\(snapshot)"
    }

    private func image(of attachment: DiskAttachment) -> String {
        guard case .rbd(let protocolRbd) = attachment.value else { return "" }
        return protocolRbd.image
    }

    /// Every deterministic image name is still untrusted cluster state: an
    /// operator or compromised client could create it out of band. Validate
    /// the format and exact feature set before any idempotent path adopts it.
    /// This is especially important for krbd, which refuses unsupported image
    /// features at map time rather than degrading them.
    ///
    /// Ceph itself adds one more feature, `operations`, while a snapshot is
    /// being removed, and leaves it there if the removal is interrupted. The
    /// volume works as before, so it must not disappear from the inventory.
    private func validatedImageSize(_ data: Data) throws -> Int64 {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let size = (object["size"] as? NSNumber)?.int64Value,
            let format = (object["format"] as? NSNumber)?.intValue,
            let rawFeatures = object["features"] as? [Any]
        else {
            throw StorageBackendError.infoFailed("rbd info returned malformed JSON")
        }
        let features = rawFeatures.compactMap { value -> String? in
            if let value = value as? String { return value }
            return (value as? [String: Any])?["feature"] as? String
        }
        var expected: Set = ["layering", "exclusive-lock"]
        if object["op_features"] as? [String] == ["snap-trash"] { expected.insert("operations") }
        guard format == 2, features.count == rawFeatures.count, Set(features) == expected else {
            throw StorageBackendError.infoFailed(
                "RBD image format or feature set is incompatible; expected format 2 with exactly layering and exclusive-lock"
            )
        }
        return size
    }

    private func validate(attachment: DiskAttachment) throws {
        guard
            case .rbd(let protocolRbd) = attachment.value,
            protocolRbd.pool == configuration.pool,
            protocolRbd.namespace == configuration.namespace,
            protocolRbd.user == cephUser,
            protocolRbd.monEndpoints.values == configuration.monEndpoints.values,
            protocolRbd.clusterID == configuration.clusterID,
            protocolRbd.credentialID == configuration.credentialID,
            protocolRbd.configPath
                == Self.configPath(
                    root: clientRoot, clusterId: validatedProtocolUUID(configuration.clusterID),
                    credentialId: validatedProtocolUUID(configuration.credentialID))
        else {
            throw StorageBackendError.infoFailed(
                "RBD attachment does not belong to this cluster, namespace, and credential")
        }
    }

    private func requireRaw(_ format: DiskFormat) throws {
        guard format == .raw else { throw StorageBackendError.unsupportedFormat(format.protocolValue) }
    }

    private func beginOperation() throws {
        try requireNotRevoked()
        activeOperations += 1
    }

    private func endOperation() {
        precondition(activeOperations > 0)
        activeOperations -= 1
        guard activeOperations == 0, !revocationWaiters.isEmpty else { return }
        let waiters = revocationWaiters
        revocationWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
    }

    private func requireNotRevoked() throws {
        guard !isRevoked else {
            throw StorageBackendError.hostMisconfiguration(
                "Ceph credential has been permanently revoked on this agent")
        }
    }

    private func requireSuccess(
        _ result: ProcessResult, operation: String,
        error: (String) -> StorageBackendError
    ) throws {
        guard result.terminationStatus == 0 else {
            throw sanitizedFailure(result, operation: operation, error: error)
        }
    }

    private func sanitizedFailure(
        _ result: ProcessResult, operation: String,
        error: (String) -> StorageBackendError
    ) -> StorageBackendError {
        // Command output is intentionally not propagated. Apart from keeping
        // failures stable across Ceph versions, this ensures an unexpectedly
        // chatty client cannot echo credential material into logs or observed
        // convergence errors.
        error("\(operation) exited with status \(result.terminationStatus)")
    }

    /// EBUSY: for `snap unprotect`, the snapshot still has clones.
    private nonisolated static func isBusy(_ result: ProcessResult) -> Bool {
        result.terminationStatus == 16
    }

    /// `rbd` prints "error opening image" for a refused credential too, so only
    /// the errno text says that something is absent.
    private nonisolated static func isNotFound(_ result: ProcessResult) -> Bool {
        let output = result.combinedOutput.lowercased()
        return output.contains("no such file or directory")
            || output.contains("no such file")
            || output.contains("does not exist")
    }

    private nonisolated static func isAlreadyProtected(_ result: ProcessResult) -> Bool {
        result.combinedOutput.lowercased().contains("already protected")
    }

    private nonisolated static func isNotProtected(_ result: ProcessResult) -> Bool {
        let output = result.combinedOutput.lowercased()
        return output.contains("not protected") || output.contains("is unprotected")
    }

    private nonisolated static func isAlreadyFlat(_ result: ProcessResult) -> Bool {
        let output = result.combinedOutput.lowercased()
        return output.contains("does not have a parent")
            || output.contains("has no parent")
            || output.contains("no parent")
    }

    private nonisolated static func isMetadataMissing(_ result: ProcessResult) -> Bool {
        let output = result.combinedOutput.lowercased()
        // The caller has just read the image, so ENOENT is about the key.
        return output.contains("no such file or directory")
            || output.contains("metadata not found")
            || output.contains("no such key")
            || output.contains("does not exist")
    }
    private func runCommand(_ executable: URL, _ arguments: [String], budget: SubprocessBudget? = nil) async throws
        -> ProcessResult
    {
        try await runSubprocess(executable, arguments, budget ?? .storage(executable: executable, arguments: arguments))
    }

}
