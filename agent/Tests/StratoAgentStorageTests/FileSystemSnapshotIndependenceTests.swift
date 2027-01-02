import Foundation
import Logging
import Testing
import StratoAgentTestSupport
import StratoShared

@testable import StratoAgentCore

/// Byte-level regressions for STR-375 against real `qemu-img` and `qemu-io`.
///
/// A filesystem volume snapshot used to be an empty qcow2 overlay backed by
/// the live volume, so a write to the volume after capture showed through
/// every block the overlay had not overridden. These tests write known
/// patterns, capture, write the volume again (standing in for a guest on a
/// later writable attachment), and read the snapshot back block by block.
///
/// They need QEMU's tools, so they are skipped on hosts without them
/// (`apt install qemu-utils`, `brew install qemu`).
@Suite(
    "Filesystem snapshots stay independent of their volume",
    .enabled(if: QemuTools.available, "qemu-img and qemu-io are not installed"))
struct FileSystemSnapshotIndependenceTests {
    private static let volumeBytes: Int64 = 4 << 20

    private func makeBackend(root: String) -> FileSystemStorageBackend {
        FileSystemStorageBackend(
            logger: Logger(label: "snapshot-independence-tests"),
            volumeStoragePath: root,
            qemuImgPath: QemuTools.qemuImg)
    }

    /// One volume with two marked regions: offset 0 is overwritten after
    /// capture, and 1 MiB is never touched again. 2 MiB starts out unallocated
    /// and is written only after capture.
    private func makeMarkedVolume(
        _ backend: FileSystemStorageBackend, format: DiskFormat
    ) async throws -> (id: String, attachment: DiskAttachment, path: String) {
        let volumeId = UUID().uuidString
        let attachment = try await backend.createVolume(
            volumeId: volumeId, sizeBytes: Self.volumeBytes, format: format)
        guard case .file(let file) = attachment.value else {
            throw QemuTools.Failure(description: "filesystem backend returned \(attachment)")
        }
        try QemuTools.io(file.path, format: format.protocolValue, "write -P 0xaa 0 64k")
        try QemuTools.io(file.path, format: format.protocolValue, "write -P 0xcc 1M 64k")
        return (volumeId, attachment, file.path)
    }

    @Test(
        "A snapshot keeps its capture-time blocks after the volume is written",
        arguments: [DiskFormat.raw, DiskFormat.qcow2])
    func snapshotKeepsCaptureTimeBlocks(format: DiskFormat) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let backend = makeBackend(root: root)
        let volume = try await makeMarkedVolume(backend, format: format)

        let snapshot = try await backend.createSnapshot(
            volumeId: volume.id, snapshotId: "snap-1", attachment: volume.attachment)

        // The later writable attachment: overwrite a captured block and fill
        // one that was a hole at capture.
        try QemuTools.io(volume.path, format: format.protocolValue, "write -P 0xbb 0 64k")
        try QemuTools.io(volume.path, format: format.protocolValue, "write -P 0xdd 2M 64k")

        #expect(QemuTools.reads(snapshot, pattern: 0xAA, at: "0"))
        #expect(QemuTools.reads(snapshot, pattern: 0xCC, at: "1M"))
        #expect(QemuTools.reads(snapshot, pattern: 0x00, at: "2M"))
        // And the volume really did change, so the reads above prove something.
        #expect(QemuTools.reads(volume.path, format: format.protocolValue, pattern: 0xBB, at: "0"))

        // Restoring is copying the snapshot back out; it must produce the
        // capture-time volume, not today's.
        let restored = "\(root)/restored.\(format.fileExtension)"
        try QemuTools.run(
            QemuTools.qemuImg, ["convert", "-f", "qcow2", "-O", format.protocolValue, snapshot, restored])
        #expect(QemuTools.reads(restored, format: format.protocolValue, pattern: 0xAA, at: "0"))
        #expect(QemuTools.reads(restored, format: format.protocolValue, pattern: 0xCC, at: "1M"))
        #expect(QemuTools.reads(restored, format: format.protocolValue, pattern: 0x00, at: "2M"))
    }

    @Test("Restoring a legacy overlay cannot replace the current volume")
    func refuseLegacyOverlay() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let backend = makeBackend(root: root)
        let volume = try await makeMarkedVolume(backend, format: .raw)
        let directory = "\(root)/\(volume.id)/snapshots"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let overlay = "\(directory)/legacy.qcow2"
        try QemuTools.run(
            QemuTools.qemuImg, ["create", "-f", "qcow2", "-F", "raw", "-b", volume.path, overlay])
        try QemuTools.io(overlay, format: "qcow2", "write -P 0xee 0 64k")
        try QemuTools.io(volume.path, format: "raw", "write -P 0xbb 1M 64k")
        #expect(QemuTools.reads(overlay, pattern: 0xBB, at: "1M"))

        await #expect(throws: StorageBackendError.self) {
            try await backend.restoreSnapshot(
                volumeId: volume.id, snapshotId: "legacy", attachment: volume.attachment,
                sizeBytes: Self.volumeBytes, generation: 1)
        }
        #expect(try await backend.restoredGeneration(volumeId: volume.id) == 0)
        #expect(QemuTools.reads(volume.path, format: "raw", pattern: 0xAA, at: "0"))
        #expect(QemuTools.reads(volume.path, format: "raw", pattern: 0xBB, at: "1M"))
    }

    @Test("Each snapshot keeps its own point in time, and deleting one spares the rest")
    func multipleSnapshotsAndDeletion() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let backend = makeBackend(root: root)
        let volume = try await makeMarkedVolume(backend, format: .qcow2)

        let first = try await backend.createSnapshot(
            volumeId: volume.id, snapshotId: "snap-1", attachment: volume.attachment)
        try QemuTools.io(volume.path, format: "qcow2", "write -P 0xbb 0 64k")
        let second = try await backend.createSnapshot(
            volumeId: volume.id, snapshotId: "snap-2", attachment: volume.attachment)
        try QemuTools.io(volume.path, format: "qcow2", "write -P 0xee 0 64k")

        #expect(QemuTools.reads(first, pattern: 0xAA, at: "0"))
        #expect(QemuTools.reads(second, pattern: 0xBB, at: "0"))

        try await backend.deleteSnapshot(volumeId: volume.id, snapshotId: "snap-1")

        #expect(!FileManager.default.fileExists(atPath: first))
        #expect(QemuTools.reads(second, pattern: 0xBB, at: "0"))
        #expect(QemuTools.reads(second, pattern: 0xCC, at: "1M"))
        #expect(QemuTools.reads(volume.path, format: "qcow2", pattern: 0xEE, at: "0"))
    }

    @Test(
        "Restoring a snapshot brings back its data once, at the size the volume has now",
        arguments: [DiskFormat.raw, DiskFormat.qcow2])
    func restore(format: DiskFormat) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let backend = makeBackend(root: root)
        let volume = try await makeMarkedVolume(backend, format: format)
        _ = try await backend.createSnapshot(
            volumeId: volume.id, snapshotId: "first", attachment: volume.attachment)
        try QemuTools.io(volume.path, format: format.protocolValue, "write -P 0xbb 0 64k")
        let second = try await backend.createSnapshot(
            volumeId: volume.id, snapshotId: "second", attachment: volume.attachment)
        try await backend.resizeVolume(attachment: volume.attachment, newSizeBytes: 2 * Self.volumeBytes)
        func restore(_ snapshot: String, generation: Int64) async throws {
            try await backend.restoreSnapshot(
                volumeId: volume.id, snapshotId: snapshot, attachment: volume.attachment,
                sizeBytes: 2 * Self.volumeBytes, generation: generation)
        }
        #expect(try await backend.restoredGeneration(volumeId: volume.id) == 0)

        try await restore("first", generation: 1)

        #expect(QemuTools.reads(volume.path, format: format.protocolValue, pattern: 0xAA, at: "0"))
        #expect(QemuTools.reads(volume.path, format: format.protocolValue, pattern: 0xCC, at: "1M"))
        #expect(try await backend.volumeInfo(attachment: volume.attachment).virtualSize == 2 * Self.volumeBytes)
        #expect(QemuTools.reads(second, pattern: 0xBB, at: "0"))
        // Another backend stands in for the agent after a restart.
        #expect(try await makeBackend(root: root).restoredGeneration(volumeId: volume.id) == 1)

        // Its VM wrote the volume again. A repeat of the same request keeps that.
        try QemuTools.io(volume.path, format: format.protocolValue, "write -P 0xee 0 64k")
        try await restore("first", generation: 1)
        #expect(QemuTools.reads(volume.path, format: format.protocolValue, pattern: 0xEE, at: "0"))
        try await restore("second", generation: 2)
        #expect(QemuTools.reads(volume.path, format: format.protocolValue, pattern: 0xBB, at: "0"))
    }

    @Test("A disk that Strato took over is restored under both of its names")
    func restoreAdoptedDisk() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let backend = makeBackend(root: root)
        let legacyPath = "\(root)/legacy-disk.qcow2"
        try QemuTools.run(QemuTools.qemuImg, ["create", "-f", "qcow2", legacyPath, "\(Self.volumeBytes)"])
        try QemuTools.io(legacyPath, format: "qcow2", "write -P 0xaa 0 64k")
        let id = UUID().uuidString
        let volume = try await backend.adoptVolume(volumeId: id, existingPath: legacyPath, format: .qcow2)
        _ = try await backend.createSnapshot(volumeId: id, snapshotId: "snap-1", attachment: volume)
        try QemuTools.io(legacyPath, format: "qcow2", "write -P 0xbb 0 64k")

        try await backend.restoreSnapshot(
            volumeId: id, snapshotId: "snap-1", attachment: volume, sizeBytes: Self.volumeBytes, generation: 1)

        #expect(QemuTools.reads(legacyPath, pattern: 0xAA, at: "0"))
        try await backend.deleteVolume(volumeId: id)
        #expect(!FileManager.default.fileExists(atPath: legacyPath))
    }

    @Test("A restore that can't finish leaves the volume as it was")
    func failedRestore() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let backend = makeBackend(root: root)
        let volume = try await makeMarkedVolume(backend, format: .qcow2)
        let snapshot = try await backend.createSnapshot(
            volumeId: volume.id, snapshotId: "snap-1", attachment: volume.attachment)
        try QemuTools.io(volume.path, format: "qcow2", "write -P 0xbb 0 64k")
        try Data("not an image".utf8).write(to: URL(fileURLWithPath: snapshot))

        for name in ["snap-1", "missing"] {
            await #expect(throws: (any Error).self) {
                try await backend.restoreSnapshot(
                    volumeId: volume.id, snapshotId: name, attachment: volume.attachment,
                    sizeBytes: Self.volumeBytes, generation: 1)
            }
        }
        #expect(QemuTools.reads(volume.path, pattern: 0xBB, at: "0"))
        #expect(try await backend.restoredGeneration(volumeId: volume.id) == 0)
    }

    /// A capture whose inventory record was lost is re-driven. It must hand
    /// back the published artifact unchanged, even though the volume has
    /// been written in between.
    @Test("Retrying a published capture keeps the original point in time")
    func retryAfterPublication() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let backend = makeBackend(root: root)
        let volume = try await makeMarkedVolume(backend, format: .raw)

        let published = try await backend.createSnapshot(
            volumeId: volume.id, snapshotId: "snap-1", attachment: volume.attachment)
        try QemuTools.io(volume.path, format: "raw", "write -P 0xbb 0 64k")
        let retried = try await backend.createSnapshot(
            volumeId: volume.id, snapshotId: "snap-1", attachment: volume.attachment)

        #expect(retried == published)
        #expect(QemuTools.reads(retried, pattern: 0xAA, at: "0"))
    }
}

/// Thin synchronous wrappers over the QEMU tools. Test-only: production code
/// goes through the backend's budgeted subprocess runner.
enum QemuTools {
    static let qemuImg = "/usr/bin/qemu-img"
    static let qemuIO = "/usr/bin/qemu-io"

    static var available: Bool {
        #if os(Linux)
        [qemuImg, qemuIO].allSatisfy { FileManager.default.isExecutableFile(atPath: $0) }
        #else
        false
        #endif
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    @discardableResult
    static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw Failure(description: "\(executable) \(arguments.joined(separator: " ")): \(text)")
        }
        return text
    }

    static func io(_ path: String, format: String, _ command: String) throws {
        try run(qemuIO, ["-f", format, "-c", command, path])
    }

    /// Whether 64 KiB at `offset` all read back as `pattern`. qemu-io exits
    /// non-zero when pattern verification fails.
    static func reads(_ path: String, format: String = "qcow2", pattern: UInt8, at offset: String) -> Bool {
        let hex = "0x" + String(pattern, radix: 16)
        return (try? io(path, format: format, "read -P \(hex) \(offset) 64k")) != nil
    }
}
