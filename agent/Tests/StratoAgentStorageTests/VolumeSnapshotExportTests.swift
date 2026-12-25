import Crypto
import Foundation
import Logging
import StratoAgentTestSupport
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentCore

/// Exporting volume snapshots, and making volumes from them (STR-12).
struct VolumeSnapshotExportTests {
    // MARK: The files

    @Test("A sparse image comes back from its files byte for byte, and stays sparse")
    func filesRoundTrip() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let source = "\(root)/source.raw"
        try sparseImage(at: source, size: 64 << 20, [(0, 0xAA, 5 << 20), (32 << 20, 0xBB, 4096)])

        var parts: [Data] = []
        let writer = RBDDiffPartWriter(directory: root, partBytes: 2 << 20) { path, number in
            #expect(number == parts.count)
            parts.append(try Data(contentsOf: URL(fileURLWithPath: path)))
        }
        try await RBDDiffFile.write(source, to: writer)

        #expect(parts.count > 1)
        #expect(parts.reduce(0) { $0 + $1.count } < 6 << 20)
        let copy = "\(root)/copy.raw"
        for part in parts {
            let path = "\(root)/file"
            try part.write(to: URL(fileURLWithPath: path))
            try RBDDiffFile.apply(path, to: copy, maximumSize: 64 << 20)
        }
        #expect(FileManager.default.contentsEqual(atPath: source, andPath: copy))
        var status = stat()
        #expect(stat(copy, &status) == 0)
        #expect(Int(status.st_blocks) * 512 < 8 << 20)
        #expect(throws: RBDDiff.FormatError.self) {
            try RBDDiffFile.apply("\(root)/file", to: copy, maximumSize: 32 << 20)
        }
    }

    @Test("An image without data still says how large it is")
    func emptyImage() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try sparseImage(at: "\(root)/source.raw", size: 1 << 20, [])
        let writer = RBDDiffPartWriter(directory: root, partBytes: 1 << 20) { path, _ in
            try RBDDiffFile.apply(path, to: "\(root)/copy.raw", maximumSize: 1 << 20)
        }
        try await RBDDiffFile.write("\(root)/source.raw", to: writer)
        #expect(writer.partCount == 1)
        #expect(ProcessRunner.fileSize(atPath: "\(root)/copy.raw") == 1 << 20)
    }

    @Test("Zeroes in a file replace what an earlier file wrote")
    func zeroesReplaceData() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let image = "\(root)/image.raw"
        try sparseImage(at: image, size: 1 << 20, [(0, 0xAA, 1 << 20)])
        let file = "\(root)/file"
        try diff(size: 1 << 20, [.zero(offset: 4096, count: 8192)]).write(to: URL(fileURLWithPath: file))
        try RBDDiffFile.apply(file, to: image, maximumSize: 1 << 20)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: image))
        #expect(bytes[4095] == 0xAA)
        #expect(bytes[4096..<12288].allSatisfy { $0 == 0 })
        #expect(bytes[12288] == 0xAA)
    }

    @Test("Records are read from pieces of any size, and named snapshots are skipped", arguments: [1, 7, 1000])
    func readsInPieces(pieceBytes: Int) throws {
        let name = Data("strato-snapshot".utf8)
        var stream = RBDDiff.header
        for tag in [RBDDiff.Tag.fromSnapshot, RBDDiff.Tag.toSnapshot] {
            stream += Data([tag, UInt8(name.count), 0, 0, 0]) + name
        }
        stream += diff(size: 1 << 20, [.data(offset: 512, bytes: Data(repeating: 7, count: 300))])
            .dropFirst(RBDDiff.header.count)
        var reader = RBDDiffReader()
        var records: [RBDDiffReader.Record] = []
        var rest = stream[...]
        while !rest.isEmpty {
            #expect(!reader.isComplete)
            reader.append(Data(rest.prefix(pieceBytes)))
            rest = rest.dropFirst(pieceBytes)
            while let record = try reader.next() { records.append(record) }
        }
        #expect(reader.isComplete)
        #expect(
            records == [.size(1 << 20), .data(offset: 512, bytes: Data(repeating: 7, count: 300)), .end])
    }

    @Test("A cut or foreign file is refused")
    func refusesBrokenFiles() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let whole = diff(size: 1 << 20, [.data(offset: 0, bytes: Data(repeating: 7, count: 4096))])
        let beyond = diff(size: 1 << 20, [.data(offset: 1 << 20, bytes: Data([1]))])
        for broken in [Data(), Data("rbd diff v2\n".utf8), whole.dropLast(), whole.dropLast(100), whole + [0], beyond] {
            try Data(broken).write(to: URL(fileURLWithPath: "\(root)/file"))
            #expect(throws: RBDDiff.FormatError.self) {
                try RBDDiffFile.apply("\(root)/file", to: "\(root)/image", maximumSize: 1 << 20)
            }
        }
    }

    // MARK: Local volumes

    @Test(
        "A local snapshot becomes a volume on another host",
        .enabled(if: QemuTools.available, "qemu-img and qemu-io are not installed"),
        arguments: [DiskFormat.raw, DiskFormat.qcow2])
    func localVolumes(format: DiskFormat) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        func backend(_ name: String) -> FileSystemStorageBackend {
            FileSystemStorageBackend(
                logger: Logger(label: "export-tests"), volumeStoragePath: "\(root)/\(name)",
                qemuImgPath: QemuTools.qemuImg, exportPartBytes: 1 << 20)
        }
        let (exporter, importer) = (backend("a"), backend("b"))
        let (volume, snapshot, copy) = (UUID().uuidString, UUID().uuidString, UUID().uuidString)
        let attachment = try await exporter.createVolume(volumeId: volume, sizeBytes: 16 << 20, format: format)
        guard case .file(let file) = attachment.value else { return }
        try QemuTools.io(file.path, format: format.protocolValue, "write -P 0xaa 0 3M")
        try QemuTools.io(file.path, format: format.protocolValue, "write -P 0xcc 15M 64k")
        _ = try await exporter.createSnapshot(volumeId: volume, snapshotId: snapshot, attachment: attachment)
        try QemuTools.io(file.path, format: format.protocolValue, "write -P 0xbb 0 64k")

        let controlPlane = ExportStore()
        // A base makes no difference here: every local export is a whole one.
        let result = try await controlPlane.transfer.export(
            volumeId: volume, snapshotId: snapshot, baseSnapshotId: UUID().uuidString, from: exporter)
        #expect(!result.incremental)
        #expect(result.partCount > 1)

        let source = try await controlPlane.source(of: [snapshot], size: 16 << 20, for: copy)
        for _ in 0..<2 {
            // The second time finds the volume, as after a restart.
            let made = try await importer.createVolume(volumeId: copy, format: format, from: source)
            guard case .file(let file) = made.value else { return }
            #expect(QemuTools.reads(file.path, format: format.protocolValue, pattern: 0xAA, at: "0"))
            #expect(QemuTools.reads(file.path, format: format.protocolValue, pattern: 0xAA, at: "2M"))
            #expect(QemuTools.reads(file.path, format: format.protocolValue, pattern: 0x00, at: "8M"))
            #expect(QemuTools.reads(file.path, format: format.protocolValue, pattern: 0xCC, at: "15M"))
            #expect(try await importer.volumeInfo(attachment: made).virtualSize == 16 << 20)
        }
        for (name, id) in [("a", volume), ("b", copy)] {
            let left = FileManager.default.enumerator(atPath: "\(root)/\(name)")?.allObjects as? [String]
            #expect(left?.contains { $0.contains(".export") || $0.contains(".import") } == false, "\(id)")
        }
    }

    // MARK: The transfer

    @Test("A chain that rewrites a volume needs room for the volume and one file, not for every layer")
    func importCapacity() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let size = 2 << 20
        let layers = (1...4).map { layer in
            diff(size: UInt64(size), [.data(offset: 0, bytes: Data(repeating: UInt8(layer), count: size))])
        }
        let source = ExportedSnapshotSource(volumeSizeBytes: Int64(size), partSizes: layers.map { Int64($0.count) }) {
            number, path in
            try layers[number].write(to: URL(fileURLWithPath: path))
        }
        #expect(source.peakBytes(converting: false) < 5 << 20)
        #expect(source.peakBytes(converting: true) < 5 << 20)
        func create(free: Int64) async throws -> DiskAttachment {
            try await FileSystemStorageBackend(
                logger: Logger(label: "export-tests"), volumeStoragePath: "\(root)/\(free)",
                freeDiskSpace: { _ in free }
            ).createVolume(volumeId: UUID().uuidString, format: .raw, from: source)
        }
        guard case .file(let file) = try await create(free: 5 << 20).value else { return }
        #expect(try Data(contentsOf: URL(fileURLWithPath: file.path)) == Data(repeating: 4, count: size))
        await #expect(throws: StorageBackendError.self) { _ = try await create(free: 3 << 20) }
    }

    @Test("A transfer survives a control plane that is away for a moment")
    func transferRetries() async throws {
        let controlPlane = ExportStore()
        controlPlane.failures.withLock { $0 = 2 }
        let backend = try await simulatedHost()
        _ = try await controlPlane.transfer.export(
            volumeId: "v", snapshotId: "s", baseSnapshotId: nil, from: backend)
        #expect(controlPlane.parts(of: "s") == [diff(size: 4096, [])])

        controlPlane.failures.withLock { $0 = 1 }
        let source = try await controlPlane.source(of: ["s"], size: 4096, for: "copy")
        #expect(source.partCount == 1)
        let copy = try await backend.createVolume(volumeId: "copy", format: .qcow2, from: source)
        #expect(try await backend.volumeInfo(attachment: copy).virtualSize == 4096)

        controlPlane.failures.withLock { $0 = .max }
        await #expect(throws: VolumeSnapshotTransfer.TransferError.self) {
            try await controlPlane.transfer.export(
                volumeId: "v", snapshotId: "s", baseSnapshotId: nil, from: backend)
        }
    }

    @Test("A file that changed on its way is not used")
    func corruptedFile() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let controlPlane = ExportStore()
        _ = try await controlPlane.transfer.export(
            volumeId: "v", snapshotId: "s", baseSnapshotId: nil, from: simulatedHost())
        let source = try await controlPlane.source(of: ["s"], size: 4096, for: "copy")
        controlPlane.damage.withLock { $0 = true }
        await #expect(throws: VolumeSnapshotTransfer.TransferError.self) {
            try await source.fetch(0, "\(root)/file")
        }
        #expect(!FileManager.default.fileExists(atPath: "\(root)/file"))
    }

    // MARK: Helpers

    /// The volume `v` with the snapshot `s`.
    private func simulatedHost() async throws -> MockStorageBackend {
        let backend = MockStorageBackend(logger: Logger(label: "export-tests"))
        let volume = try await backend.createVolume(volumeId: "v", sizeBytes: 4096, format: .qcow2)
        _ = try await backend.createSnapshot(volumeId: "v", snapshotId: "s", attachment: volume)
        return backend
    }

    private func sparseImage(at path: String, size: UInt64, _ ranges: [(UInt64, UInt8, Int)]) throws {
        FileManager.default.createFile(atPath: path, contents: nil)
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try file.truncate(atOffset: size)
        for (offset, byte, count) in ranges {
            try file.seek(toOffset: offset)
            try file.write(contentsOf: Data(repeating: byte, count: count))
        }
        try file.close()
    }

    private func diff(size: UInt64, _ records: [RBDDiffReader.Record]) -> Data {
        var stream = RBDDiff.header + Data([RBDDiff.Tag.size]) + RBDDiff.bytes(size)
        for record in records {
            switch record {
            case .data(let offset, let bytes):
                stream += Data([RBDDiff.Tag.data]) + RBDDiff.bytes(offset) + RBDDiff.bytes(UInt64(bytes.count)) + bytes
            case .zero(let offset, let count):
                stream += Data([RBDDiff.Tag.zero]) + RBDDiff.bytes(offset) + RBDDiff.bytes(count)
            case .size, .end:
                break
            }
        }
        return stream + Data([RBDDiff.Tag.end])
    }
}

/// The control plane's side of a transfer, in memory.
final class ExportStore: Sendable {
    /// How many of the next requests fail because the control plane is away.
    let failures = Mutex(0)
    /// Whether files arrive damaged.
    let damage = Mutex(false)
    private let uploads = Mutex<[String: Data]>([:])
    private let sources = Mutex<[String: (size: Int64, parts: [Data])]>([:])

    var transfer: VolumeSnapshotTransfer {
        VolumeSnapshotTransfer(
            controlPlaneBaseURL: "https://control-plane",
            downloadFile: { url, path in
                try self.answer()
                try self.file(url.path).write(to: URL(fileURLWithPath: path))
            },
            uploadFile: { url, path in
                try self.answer()
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                self.uploads.withLock { $0[url.path] = data }
            },
            retryDelays: Array(repeating: .milliseconds(1), count: 3))
    }

    /// The files of a snapshot's only complete attempt.
    func parts(of snapshotID: String) -> [Data] {
        uploads.withLock { uploads in
            let prefix = "/agent/volume-snapshots/\(snapshotID)/exports/"
            guard
                let (path, summary) = uploads.first(where: { $0.key.hasPrefix(prefix) && !$0.key.contains("/parts/") }),
                let attempt = try? WireProtocol.makeDecoder().decode(ExportedSnapshotAttempt.self, from: summary)
            else { return [] }
            return (0..<attempt.partCount).compactMap { uploads["\(path)/parts/\($0)"] }
        }
    }

    /// Lets a volume be made from these exports, a whole one first.
    func source(of snapshotIDs: [String], size: Int64, for volumeID: String) async throws -> ExportedSnapshotSource {
        let files = snapshotIDs.flatMap(parts(of:))
        sources.withLock { $0[volumeID] = (size, files) }
        return try await transfer.source(volumeId: volumeID)
    }

    private func answer() throws {
        let isAway = failures.withLock { left in
            guard left > 0 else { return false }
            left -= 1
            return true
        }
        if isAway { throw MTLSArtifactDownloader.DownloadFailure(reason: "away", isTransient: true) }
    }

    private func file(_ path: String) throws -> Data {
        let components = path.split(separator: "/").map(String.init)
        guard let source = sources.withLock({ $0[components[2]] }) else {
            throw MTLSArtifactDownloader.DownloadFailure(reason: "not found", isTransient: false)
        }
        if components.count == 6, let number = Int(components[5]) {
            return damage.withLock { $0 } ? Data(source.parts[number].reversed()) : source.parts[number]
        }
        return try WireProtocol.makeEncoder().encode(
            ExportedSnapshotManifest(
                volumeSizeBytes: source.size,
                parts: source.parts.map { part in
                    .init(
                        sizeBytes: Int64(part.count),
                        sha256: SHA256.hash(data: part).map { String(format: "%02x", $0) }.joined())
                }))
    }
}
