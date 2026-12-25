import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime

/// Records which way a volume was made.
private actor ImageBaseStorage: CephStorageBackend {
    private let attachment = DiskAttachment.file(path: "/unused/disk.raw", format: .raw)
    private var bases: Set<String> = []
    private(set) var clones: [String] = []
    private(set) var imports: [String] = []

    func addBase(_ id: String) { bases.insert(id) }

    func createVolumeFromImage(
        volumeId: String, imageInfo _: ImageInfo, format _: DiskFormat, artifactKind _: ArtifactKind
    ) async throws -> DiskAttachment {
        imports.append(volumeId)
        return attachment
    }
    func cloneImageBase(baseVolumeId: String, targetVolumeId: String) async throws -> DiskAttachment? {
        guard bases.contains(baseVolumeId) else { return nil }
        clones.append(targetVolumeId)
        return attachment
    }
    func volumeInfo(attachment _: DiskAttachment) async throws -> VolumeInfoResult {
        VolumeInfoResult(actualSize: 1, virtualSize: 1, format: "raw", dirty: false, encrypted: false)
    }

    func createVolume(volumeId _: String, sizeBytes _: Int64, format _: DiskFormat) async throws -> DiskAttachment {
        attachment
    }
    func inspectVolume(volumeId _: String) async throws -> DiskAttachment? { nil }
    func deleteVolume(volumeId _: String) async throws {}
    func rejectVolume(volumeId _: String) async throws {}
    func resizeVolume(attachment _: DiskAttachment, newSizeBytes _: Int64) async throws {}
    func createSnapshot(
        volumeId _: String, snapshotId _: String, attachment _: DiskAttachment
    ) async throws -> String { "/unused" }
    func deleteSnapshot(volumeId _: String, snapshotId _: String) async throws {}
    func cloneVolume(
        sourceVolumeId _: String, sourceAttachment _: DiskAttachment, targetVolumeId _: String
    ) async throws -> DiskAttachment { attachment }
    func listVolumes() async throws -> [String: DiskAttachment] { [:] }
    func invalidateForCredentialRevocation() async {}
}

@Suite("Creating Ceph volumes from an image")
struct CephImageBaseCreateTests {
    @Test("A volume waits for its image base and is then cloned from it")
    func waitsForImageBase() async throws {
        let (agent, storage) = await makeAgent()
        let base = UUID()
        let item = createItem(imageBase: base)

        await #expect {
            try await agent.volumeReconcileCreate(item)
        } throws: { error in
            // A dependency wait, which uses up none of the volume's attempts.
            if case ConvergenceError.sourceNotReady = error { true } else { false }
        }
        #expect(await storage.imports.isEmpty)

        await storage.addBase(base.uuidString)
        try await agent.volumeReconcileCreate(item)
        #expect(await storage.clones == [item.id])
        #expect(await storage.imports.isEmpty)
    }

    @Test("A volume without an image base imports the image")
    func importsWithoutImageBase() async throws {
        let (agent, storage) = await makeAgent()
        let item = createItem(imageBase: nil)
        try await agent.volumeReconcileCreate(item)
        #expect(await storage.imports == [item.id])
        #expect(await storage.clones.isEmpty)
    }

    private func makeAgent() async -> (Agent, ImageBaseStorage) {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let agent = Agent(
            agentID: "test", webSocketURL: "ws://localhost/agent/ws",
            configuration: runtimeTestConfiguration(path: path), logger: Logger(label: "image-base-test"))
        let storage = ImageBaseStorage()
        await agent.installCephBackend(storage)
        return (agent, storage)
    }

    private func createItem(imageBase: UUID?) -> ReconcileWorkItem {
        let id = UUID()
        let image = ImageInfo(imageId: UUID(), projectId: UUID(), architecture: .x86_64, artifacts: [])
        let desired = DesiredVolumeState(
            volumeId: id, desiredStatus: .present, generation: 1, sizeBytes: 1, format: "raw",
            storage: .ceph(
                CephVolumeStorage(
                    clusterId: UUID(), fsid: UUID().uuidString, pool: "strato", namespace: "p1",
                    clientName: "client.p1", monEndpoints: ["v2:127.0.0.1:3300"], credentialId: UUID(),
                    keyring: "unused", messengerMode: .secure)),
            source: .image(image, artifactKind: .diskImage, imageBaseVolumeId: imageBase))
        return ReconcileWorkItem(
            kind: .volume, id: id.uuidString, generation: 1, steps: [.create], target: .volume(desired))
    }
}

extension Agent {
    fileprivate func installCephBackend(_ backend: any CephStorageBackend) {
        storageBackends = StorageBackendRegistry(
            local: MockStorageBackend(logger: Logger(label: "unused"), volumeStoragePath: "/unused"),
            makeCeph: { _ in backend })
    }
}
