import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

/// Runs the backend against a real Ceph cluster, because what matters here is
/// what `rbd` refuses and how it says so.
///
/// `STRATO_TEST_CEPH_LAB` names a directory with `ceph.conf` and `p1.keyring`,
/// for the user `client.p1` in the pool `strato` and namespace `p1`.
@Suite("Ceph RBD on a real cluster", .serialized, .enabled(if: CephLab.directory != nil))
struct CephRBDClusterTests {
    @Test("Volumes cloned from an image share its bytes, and outlive the image")
    func clonesShareAndOutliveTheirImage() async throws {
        let lab = try CephLab()
        defer { lab.cleanUp() }
        let (agentA, agentB) = (lab.makeBackend(), lab.makeBackend())
        let base = UUID().uuidString
        let volumes = (0..<4).map { _ in UUID().uuidString }

        #expect(try await agentA.cloneImageBase(baseVolumeId: base, targetVolumeId: volumes[0]) == nil)

        _ = try await agentA.createVolumeFromImage(
            volumeId: base, imageInfo: lab.imageInfo, format: .raw, artifactKind: .diskImage)
        // Two hosts, and two volumes at a time on each.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, volume) in volumes.enumerated() {
                let agent = index % 2 == 0 ? agentA : agentB
                group.addTask {
                    let clone = try await agent.cloneImageBase(baseVolumeId: base, targetVolumeId: volume)
                    #expect(clone != nil)
                }
            }
            try await group.waitForAll()
        }

        for volume in volumes {
            // Reads through `validatedImageSize`, which refuses extra features.
            let attachment = try #require(try await agentB.inspectVolume(volumeId: volume))
            #expect(try await agentB.volumeInfo(attachment: attachment).virtualSize == CephLab.imageBytes)
            #expect(try lab.storedObjects(volume) == 0)
            #expect(try lab.export(volume) == lab.image)
        }
        let grown = try #require(try await agentA.inspectVolume(volumeId: volumes[0]))
        try await agentA.resizeVolume(attachment: grown, newSizeBytes: CephLab.imageBytes * 2)
        #expect(try await agentA.volumeInfo(attachment: grown).virtualSize == CephLab.imageBytes * 2)

        try await agentA.deleteVolume(volumeId: base)
        #expect(try await agentA.inspectVolume(volumeId: base) == nil)
        #expect(try await agentA.cloneImageBase(baseVolumeId: base, targetVolumeId: UUID().uuidString) == nil)
        let retired = "strato-retired-\(base.lowercased())"
        #expect(try lab.images().contains(retired))
        #expect(try lab.export(volumes[1]) == lab.image)
        // An agent that restarts before it reports the deletion runs it again.
        try await agentB.deleteVolume(volumeId: base)

        for volume in volumes.dropLast() { try await agentB.deleteVolume(volumeId: volume) }
        #expect(try lab.images().contains(retired))
        #expect(try lab.export(volumes[3]) == lab.image)
        try await agentA.deleteVolume(volumeId: volumes[3])
        #expect(try lab.images().isEmpty)
    }

    @Test("An image without clones is deleted at once")
    func unusedImageIsDeleted() async throws {
        let lab = try CephLab()
        defer { lab.cleanUp() }
        let agent = lab.makeBackend()
        let (base, volume) = (UUID().uuidString, UUID().uuidString)
        _ = try await agent.createVolumeFromImage(
            volumeId: base, imageInfo: lab.imageInfo, format: .raw, artifactKind: .diskImage)
        _ = try await agent.cloneImageBase(baseVolumeId: base, targetVolumeId: volume)
        try await agent.deleteVolume(volumeId: volume)

        try await agent.deleteVolume(volumeId: base)

        #expect(try lab.images().isEmpty)
    }

    @Test("A refused credential is an error, not a missing volume")
    func refusedCredentialIsNotAbsence() async throws {
        let lab = try CephLab()
        defer { lab.cleanUp() }
        let agent = lab.makeBackend(namespace: "p2")

        await #expect(throws: StorageBackendError.self) {
            _ = try await agent.inspectVolume(volumeId: UUID().uuidString)
        }
    }

    @Test("A copy of a volume works after its source and its image are deleted")
    func copyOutlivesItsSources() async throws {
        let lab = try CephLab()
        defer { lab.cleanUp() }
        let agent = lab.makeBackend()
        let (base, volume, copy) = (UUID().uuidString, UUID().uuidString, UUID().uuidString)
        _ = try await agent.createVolumeFromImage(
            volumeId: base, imageInfo: lab.imageInfo, format: .raw, artifactKind: .diskImage)
        let source = try #require(try await agent.cloneImageBase(baseVolumeId: base, targetVolumeId: volume))

        _ = try await agent.cloneVolume(
            sourceVolumeId: volume, sourceAttachment: source, targetVolumeId: copy)

        try await agent.deleteVolume(volumeId: volume)
        try await agent.deleteVolume(volumeId: base)
        #expect(try await agent.listVolumes().keys.elementsEqual([copy]))
        #expect(try lab.export(copy) == lab.image)
        try await agent.deleteVolume(volumeId: copy)
        #expect(try lab.images().isEmpty)
    }

    @Test("A snapshot and a clone each hold one moment of a volume that is being written")
    func copiesUnderAWriter() async throws {
        let lab = try CephLab()
        defer { lab.cleanUp() }
        let agent = lab.makeBackend()
        let (volume, clone, snapshot) = (UUID().uuidString, UUID().uuidString, UUID().uuidString)
        let source = try await agent.createVolume(volumeId: volume, sizeBytes: CephLab.imageBytes, format: .raw)
        let writer = try lab.startWriter(volume)
        defer { writer.stop() }

        _ = try await agent.createSnapshot(volumeId: volume, snapshotId: snapshot, attachment: source)
        let atSnapshot = try lab.lastWrite(volume, snapshot: "strato-snapshot-\(snapshot.lowercased())")
        _ = try await agent.cloneVolume(sourceVolumeId: volume, sourceAttachment: source, targetVolumeId: clone)
        let atClone = try lab.lastWrite(clone)
        try await Task.sleep(for: .milliseconds(500))
        writer.stop()

        #expect(atSnapshot > 0)
        #expect(atClone > atSnapshot)
        #expect(try lab.lastWrite(volume) > atClone, "the writer must have carried on")
        #expect(try lab.lastWrite(clone) == atClone)
        try await agent.deleteVolume(volumeId: volume)
        #expect(try lab.lastWrite(clone) == atClone)
        try await agent.deleteVolume(volumeId: clone)
        #expect(try lab.images().isEmpty)
    }

    @Test("Restoring a snapshot brings back its data once, at the size the volume has now")
    func restoreSnapshot() async throws {
        let lab = try CephLab()
        defer { lab.cleanUp() }
        let agent = lab.makeBackend()
        let (volume, clone) = (UUID().uuidString, UUID().uuidString)
        let (first, second) = (UUID().uuidString, UUID().uuidString)
        let source = try await agent.createVolume(volumeId: volume, sizeBytes: CephLab.imageBytes, format: .raw)
        func write(_ count: UInt64) throws -> UInt64 {
            let writer = try lab.startWriter(volume, count: count)
            writer.process.waitUntilExit()
            writer.stop()
            return try lab.lastWrite(volume)
        }
        let atFirst = try write(100)
        _ = try await agent.createSnapshot(volumeId: volume, snapshotId: first, attachment: source)
        try await agent.resizeVolume(attachment: source, newSizeBytes: 2 * CephLab.imageBytes)
        let atSecond = try write(200)
        try #require(atFirst == 100 && atSecond == 200)
        _ = try await agent.createSnapshot(volumeId: volume, snapshotId: second, attachment: source)
        func restore(_ snapshot: String, generation: Int64) async throws {
            try await agent.restoreSnapshot(
                volumeId: volume, snapshotId: snapshot, attachment: source,
                sizeBytes: 2 * CephLab.imageBytes, generation: generation)
        }
        #expect(try await agent.restoredGeneration(volumeId: volume) == 0)

        try await restore(first, generation: 1)
        #expect(try lab.lastWrite(volume) == atFirst)
        #expect(try await agent.volumeInfo(attachment: source).virtualSize == 2 * CephLab.imageBytes)
        // Another host reads the record with the volume.
        #expect(try await lab.makeBackend().restoredGeneration(volumeId: volume) == 1)

        // Its VM wrote the volume again. A repeat of the same request keeps that.
        let afterRestore = try write(300)
        try await restore(first, generation: 1)
        #expect(try lab.lastWrite(volume) == afterRestore)

        // A clone copies the metadata of its source, but was never restored.
        _ = try await agent.cloneVolume(sourceVolumeId: volume, sourceAttachment: source, targetVolumeId: clone)
        #expect(try await agent.restoredGeneration(volumeId: clone) == 0)

        try await restore(second, generation: 2)
        #expect(try lab.lastWrite(volume) == atSecond)
        #expect(try lab.lastWrite(clone) == afterRestore)
        await #expect(throws: StorageBackendError.self) {
            try await restore(UUID().uuidString, generation: 3)
        }
        #expect(try await agent.restoredGeneration(volumeId: volume) == 2)

        try await agent.deleteVolume(volumeId: volume)
        try await agent.deleteVolume(volumeId: clone)
        #expect(try lab.images().isEmpty)
    }

    @Test("An export after another holds only the changes, and both make a volume anywhere")
    func exportSnapshots() async throws {
        let lab = try CephLab()
        defer { lab.cleanUp() }
        let agent = lab.makeBackend(exportPartBytes: 1 << 20)
        let volume = UUID().uuidString
        let (first, second, early) = (UUID().uuidString, UUID().uuidString, UUID().uuidString)
        let base = UUID().uuidString
        _ = try await agent.createVolumeFromImage(
            volumeId: base, imageInfo: lab.imageInfo, format: .raw, artifactKind: .diskImage)
        // The volume reads most of its data from an image that stays behind.
        let source = try #require(try await agent.cloneImageBase(baseVolumeId: base, targetVolumeId: volume))
        _ = try await agent.createSnapshot(volumeId: volume, snapshotId: early, attachment: source)
        try lab.write(volume, byte: 0x11, at: 1 << 20, count: 8192)
        _ = try await agent.createSnapshot(volumeId: volume, snapshotId: first, attachment: source)
        let atFirst = try lab.export(volume)
        try lab.write(volume, byte: 0x22, at: 0, count: 4096)
        try lab.write(volume, byte: 0x00, at: 1 << 20, count: 4096)
        try await agent.resizeVolume(attachment: source, newSizeBytes: 2 * CephLab.imageBytes)
        _ = try await agent.createSnapshot(volumeId: volume, snapshotId: second, attachment: source)
        let atSecond = try lab.export(volume)
        try lab.write(volume, byte: 0x33, at: 0, count: 4096)

        let controlPlane = ExportStore()
        func export(_ snapshot: String, basedOn base: String?) async throws -> SnapshotExportResult {
            try await controlPlane.transfer.export(
                volumeId: volume, snapshotId: snapshot, baseSnapshotId: base, from: agent)
        }
        let whole = try await export(first, basedOn: nil)
        #expect(!whole.incremental)
        #expect(whole.partCount > 1)
        #expect(try await export(second, basedOn: first).incremental)
        let changes = controlPlane.parts(of: second).reduce(0) { $0 + $1.count }
        #expect(changes > 0 && changes < 1 << 20)

        let other = lab.makeBackend()
        let local = FileSystemStorageBackend(
            logger: Logger(label: "ceph-lab"), volumeStoragePath: "\(lab.root)/local", exportPartBytes: 1 << 20)
        for (layers, size, bytes) in [
            ([first], CephLab.imageBytes, atFirst), ([first, second], 2 * CephLab.imageBytes, atSecond),
        ] {
            let copy = UUID().uuidString
            let made = try await other.createVolume(
                volumeId: copy, format: .raw,
                from: try await controlPlane.source(of: layers, size: size, for: copy))
            #expect(try await other.volumeInfo(attachment: made).virtualSize == size)
            #expect(try lab.export(copy) == bytes)

            let onDisk = try await local.createVolume(
                volumeId: copy, format: .raw,
                from: try await controlPlane.source(of: layers, size: size, for: copy))
            guard case .file(let file) = onDisk.value else { return }
            let data = try Data(contentsOf: URL(fileURLWithPath: file.path))
            #expect(data.count == Int(size))
            #expect(data.prefix(bytes.count) == bytes)

            // And back from a local host into the pool.
            let (localSnapshot, returned) = (UUID().uuidString, UUID().uuidString)
            _ = try await local.createSnapshot(volumeId: copy, snapshotId: localSnapshot, attachment: onDisk)
            _ = try await controlPlane.transfer.export(
                volumeId: copy, snapshotId: localSnapshot, baseSnapshotId: nil, from: local)
            _ = try await other.createVolume(
                volumeId: returned, format: .raw,
                from: try await controlPlane.source(of: [localSnapshot], size: size, for: returned))
            #expect(try lab.export(returned) == bytes)
            for volume in [copy, returned] { try await other.deleteVolume(volumeId: volume) }
        }

        // Neither a later snapshot nor a deleted one can be compared with.
        #expect(try await !export(first, basedOn: second).incremental)
        try await agent.deleteSnapshot(volumeId: volume, snapshotId: early)
        #expect(try await !export(first, basedOn: early).incremental)
        await #expect(throws: StorageBackendError.self) { try await export(early, basedOn: nil) }

        try await agent.deleteVolume(volumeId: volume)
        try await agent.deleteVolume(volumeId: base)
        #expect(try lab.images().isEmpty)
    }

    @Test("A volume whose files can't be fetched leaves nothing in the pool")
    func failedImport() async throws {
        let lab = try CephLab()
        defer { lab.cleanUp() }
        let source = ExportedSnapshotSource(
            volumeSizeBytes: CephLab.imageBytes, storedBytes: 1, partCount: 1
        ) { _, _ in throw StorageBackendError.createFailed("away") }
        await #expect(throws: StorageBackendError.self) {
            try await lab.makeBackend().createVolume(volumeId: UUID().uuidString, format: .raw, from: source)
        }
        #expect(try lab.images().isEmpty)
    }

    @Test("A long chain of clones ends in a full copy")
    func longCloneChainIsCut() async throws {
        let lab = try CephLab()
        defer { lab.cleanUp() }
        let agent = lab.makeBackend()
        let volumes = (0...CephRBDStorageBackend.maximumAncestors + 1).map { _ in UUID().uuidString }
        var attachment = try await agent.createVolumeFromImage(
            volumeId: volumes[0], imageInfo: lab.imageInfo, format: .raw, artifactKind: .diskImage)
        for (source, target) in zip(volumes, volumes.dropFirst()) {
            attachment = try await agent.cloneVolume(
                sourceVolumeId: source, sourceAttachment: attachment, targetVolumeId: target)
        }
        #expect(try lab.storedObjects(volumes[volumes.count - 2]) == 0)
        #expect(try lab.storedObjects(volumes[volumes.count - 1]) > 0)
        #expect(
            try !lab.images().contains("strato-clone-marker-\(volumes[volumes.count - 1].lowercased())"))

        for volume in volumes.dropLast() { try await agent.deleteVolume(volumeId: volume) }
        #expect(try await agent.listVolumes().count == 1)
        #expect(try lab.images().allSatisfy { !$0.hasPrefix("strato-retired-") })
        #expect(try lab.export(volumes[volumes.count - 1]) == lab.image)
        try await agent.deleteVolume(volumeId: volumes[volumes.count - 1])
        #expect(try lab.images().isEmpty)
    }
}

private struct CephLab: Sendable {
    static let directory = ProcessInfo.processInfo.environment["STRATO_TEST_CEPH_LAB"]
    static let imageBytes: Int64 = 12 * 1024 * 1024

    let root: String
    let image: Data
    private let fsid: String
    private let monitor: String
    private let keyring: String
    private let credentialID = UUID()
    private let clusterID = UUID()

    init() throws {
        let directory = try #require(Self.directory)
        let conf = try String(contentsOfFile: "\(directory)/ceph.conf", encoding: .utf8)
        func setting(_ name: String) throws -> String {
            let line = try #require(conf.split(separator: "\n").first { $0.hasPrefix("\(name) = ") })
            return line.dropFirst(name.count + 3).trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        }
        fsid = try setting("fsid")
        monitor = try setting("mon_host")
        keyring = try String(contentsOfFile: "\(directory)/p1.keyring", encoding: .utf8)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ceph-lab-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        image = Data((0..<Int(Self.imageBytes)).map { UInt8(truncatingIfNeeded: $0 / 4096 + 1) })
        try image.write(to: URL(fileURLWithPath: "\(root)/image.raw"))
        try #require(try images().isEmpty, "the namespace p1 must be empty")
    }

    var imageInfo: ImageInfo {
        ImageInfo(imageId: UUID(), projectId: UUID(), architecture: .x86_64, artifacts: [])
    }

    /// Each backend is another host: its own client files and its own memory.
    func makeBackend(
        namespace: String = "p1", exportPartBytes: Int = CephRBDStorageBackend.exportPartBytes
    ) -> CephRBDStorageBackend {
        CephRBDStorageBackend(
            logger: Logger(label: "ceph-lab"),
            configuration: CephVolumeStorage(
                clusterId: clusterID, fsid: fsid, pool: "strato", namespace: namespace,
                clientName: "client.p1", monEndpoints: [monitor], credentialId: credentialID,
                keyring: keyring, messengerMode: .secure),
            imageSource: LabImage(path: "\(root)/image.raw"),
            clientRoot: "\(root)/\(UUID().uuidString)", exportPartBytes: exportPartBytes)
    }

    func images() throws -> [String] {
        let names = String(decoding: try rbd(["ls", "strato/p1"]), as: UTF8.self)
        return names.split(separator: "\n").map(String.init)
    }

    /// The objects that the volume stores itself, without what it reads from its parent.
    func storedObjects(_ volume: String) throws -> Int {
        struct Info: Decodable { let block_name_prefix: String }
        let info = try JSONDecoder().decode(
            Info.self, from: try rbd(["info", coordinate(volume), "--format", "json"]))
        let directory = try #require(Self.directory)
        let objects = try run(
            "/usr/bin/rados",
            [
                "--conf", "\(directory)/ceph.conf", "--name", "client.p1", "--keyring", "\(directory)/p1.keyring",
                "--pool", "strato", "--namespace", "p1", "ls",
            ])
        return String(decoding: objects, as: UTF8.self).split(separator: "\n")
            .count { $0.hasPrefix(info.block_name_prefix) }
    }

    func export(_ volume: String, snapshot: String? = nil) throws -> Data {
        let source = coordinate(volume) + (snapshot.map { "@\($0)" } ?? "")
        return try rbd(["export", "--no-progress", source, "-"]).prefix(Int(Self.imageBytes))
    }

    /// Writes one byte value over a range, as a guest would.
    func write(_ volume: String, byte: UInt8, at offset: Int, count: Int) throws {
        let directory = try #require(Self.directory)
        _ = try run(
            "/usr/bin/python3.12",
            [
                "-c",
                """
                import rados, rbd
                cluster = rados.Rados(conffile="\(directory)/ceph.conf", name="client.p1",
                                      conf={"keyring": "\(directory)/p1.keyring"})
                cluster.connect()
                context = cluster.open_ioctx("strato")
                context.set_namespace("p1")
                with rbd.Image(context, "strato-volume-\(volume.lowercased())") as image:
                    image.write(bytes([\(byte)]) * \(count), \(offset))
                """,
            ])
    }

    /// Starts a client that owns the volume's lock, as QEMU does, and writes
    /// numbered 4 KiB blocks round and round, each after the one before is safe.
    func startWriter(_ volume: String, count: UInt64 = .max) throws -> Writer {
        let directory = try #require(Self.directory)
        let script = """
            import rados, rbd, select, struct, sys
            cluster = rados.Rados(conffile="\(directory)/ceph.conf", name="client.p1",
                                  conf={"keyring": "\(directory)/p1.keyring"})
            cluster.connect()
            context = cluster.open_ioctx("strato")
            context.set_namespace("p1")
            image = rbd.Image(context, "strato-volume-\(volume.lowercased())")
            number = 0
            while number < \(count) and not select.select([sys.stdin], [], [], 0)[0]:
                number += 1
                image.write(struct.pack("<Q", number) * 512, (number - 1) % \(Self.imageBytes / 4096) * 4096)
                image.flush()
                if number == 20:
                    print("ready", flush=True)
            image.close()
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3.12")
        process.arguments = ["-c", script]
        let output = Pipe()
        process.standardOutput = output
        let input = Pipe()
        process.standardInput = input
        try process.run()
        _ = try #require(try output.fileHandleForReading.read(upToCount: 1), "the writer did not start")
        return Writer(process: process, input: input.fileHandleForWriting)
    }

    struct Writer {
        let process: Process
        let input: FileHandle

        /// Closing its input lets the writer give up the lock before it exits.
        func stop() {
            try? input.close()
            process.waitUntilExit()
        }
    }

    /// The number of the last write that these bytes hold. Fails if they hold a
    /// write without every write before it.
    func lastWrite(_ volume: String, snapshot: String? = nil) throws -> UInt64 {
        let data = try export(volume, snapshot: snapshot)
        let blocks = data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 4096).map { offset in
                (
                    bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self),
                    bytes.loadUnaligned(fromByteOffset: offset + 4088, as: UInt64.self)
                )
            }
        }
        let last = blocks.map(\.0).max() ?? 0
        for (index, block) in blocks.enumerated() {
            let count = UInt64(blocks.count)
            let position = UInt64(index)
            // The newest write to this block that is not after the last one.
            let expected = last <= position ? 0 : (last - 1 - position) / count * count + position + 1
            try #require(block.0 == expected && block.1 == expected, "block \(index) is torn")
        }
        return last
    }

    func cleanUp() { try? FileManager.default.removeItem(atPath: root) }

    private func coordinate(_ volume: String) -> String { "strato/p1/strato-volume-\(volume.lowercased())" }

    private func rbd(_ arguments: [String]) throws -> Data {
        let directory = try #require(Self.directory)
        return try run(
            "/usr/bin/rbd",
            ["--conf", "\(directory)/ceph.conf", "--name", "client.p1", "--keyring", "\(directory)/p1.keyring"]
                + arguments)
    }

    private func run(_ executable: String, _ arguments: [String]) throws -> Data {
        let output = "\(root)/\(UUID().uuidString)"
        FileManager.default.createFile(atPath: output, contents: nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: output))
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return try Data(contentsOf: URL(fileURLWithPath: output))
    }
}

private struct LabImage: ImageSource {
    let path: String
    func localImagePath(for _: ImageInfo, kind _: ArtifactKind) async throws -> String { path }
}
