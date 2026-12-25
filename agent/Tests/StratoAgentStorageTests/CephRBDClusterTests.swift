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

    @Test("A full copy of a cloned volume does not depend on the image")
    func fullCopyOfClone() async throws {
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
        #expect(try lab.images() == ["strato-volume-\(copy.lowercased())"])
        #expect(try lab.export(copy) == lab.image)
        try await agent.deleteVolume(volumeId: copy)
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
    func makeBackend(namespace: String = "p1") -> CephRBDStorageBackend {
        CephRBDStorageBackend(
            logger: Logger(label: "ceph-lab"),
            configuration: CephVolumeStorage(
                clusterId: clusterID, fsid: fsid, pool: "strato", namespace: namespace,
                clientName: "client.p1", monEndpoints: [monitor], credentialId: credentialID,
                keyring: keyring, messengerMode: .secure),
            imageSource: LabImage(path: "\(root)/image.raw"),
            clientRoot: "\(root)/\(UUID().uuidString)")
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

    func export(_ volume: String) throws -> Data {
        try rbd(["export", "--no-progress", coordinate(volume), "-"]).prefix(Int(Self.imageBytes))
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
