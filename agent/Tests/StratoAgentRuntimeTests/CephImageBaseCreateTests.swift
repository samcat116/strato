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
    private(set) var snapshots: [String] = []
    private(set) var copies: [String] = []
    private(set) var restores: [String] = []
    private var existing: Set<String> = []

    func addBase(_ id: String) { bases.insert(id) }
    func addVolume(_ id: String) { existing.insert(id) }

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
    func inspectVolume(volumeId: String) async throws -> DiskAttachment? {
        existing.contains(volumeId) ? attachment : nil
    }
    func deleteVolume(volumeId _: String) async throws {}
    func rejectVolume(volumeId _: String) async throws {}
    func resizeVolume(attachment _: DiskAttachment, newSizeBytes _: Int64) async throws {}
    func createSnapshot(
        volumeId _: String, snapshotId: String, attachment _: DiskAttachment
    ) async throws -> String {
        snapshots.append(snapshotId)
        return "/unused"
    }
    func deleteSnapshot(volumeId _: String, snapshotId _: String) async throws {}
    func restoreSnapshot(
        volumeId _: String, snapshotId: String, attachment _: DiskAttachment, sizeBytes: Int64, generation: Int64
    ) async throws {
        restores.append("\(snapshotId) \(sizeBytes) \(generation)")
    }
    func cloneVolume(
        sourceVolumeId _: String, sourceAttachment _: DiskAttachment, targetVolumeId: String
    ) async throws -> DiskAttachment {
        copies.append(targetVolumeId)
        return attachment
    }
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

    @Test("A Ceph volume in use by a VM is snapshotted and cloned without asking for the VM's state")
    func copiesVolumeInUse() async throws {
        let (agent, storage) = await makeAgent()
        let storageConfiguration = ceph()
        let (source, holder) = (UUID(), UUID())
        await storage.addVolume(source.uuidString)
        await agent.recordCephVolumeInUse(
            DesiredVolumeState(
                volumeId: source, desiredStatus: .present, generation: 1, sizeBytes: 1, format: "raw",
                storage: storageConfiguration),
            holder: holder)

        let snapshot = DesiredSnapshotState(
            snapshotId: UUID(), kind: .volumeSnapshot, parentId: source, desiredStatus: .present, generation: 1,
            // Agents never learn the holder from a current control plane, but one from before STR-12 names it.
            capture: DesiredSnapshotCapture(attachedVMId: holder), volumeStorage: storageConfiguration)
        try await agent.snapshotReconcileCapture(
            ReconcileWorkItem(
                kind: .volumeSnapshot, id: snapshot.snapshotID, generation: 1, steps: [.create],
                target: .snapshot(snapshot)))
        #expect(await storage.snapshots == [snapshot.snapshotID])

        let clone = DesiredVolumeState(
            volumeId: UUID(), desiredStatus: .present, generation: 1, sizeBytes: 1, format: "raw",
            storage: storageConfiguration, source: .clone(from: source, sourceVMId: holder))
        try await agent.volumeReconcileCreate(
            ReconcileWorkItem(
                kind: .volume, id: clone.volumeID, generation: 1, steps: [.create], target: .volume(clone)))
        #expect(await storage.copies == [clone.volumeID])
    }

    @Test("A volume is restored only when no VM can be writing it")
    func restoreNeedsAStoppedVM() async throws {
        let (agent, storage) = await makeAgent()
        let (volume, snapshot) = (UUID(), UUID())
        await storage.addVolume(volume.uuidString)
        let desired = DesiredVolumeState(
            volumeId: volume, desiredStatus: .present, generation: 2, sizeBytes: 7, format: "raw", storage: ceph(),
            restore: DesiredRestore(generation: 3, snapshotId: snapshot))
        let item = ReconcileWorkItem(
            kind: .volume, id: volume.uuidString, generation: 2, steps: [.restore], target: .volume(desired))

        // Its VM's state can't be read, so it may be running.
        let holder = UUID()
        await agent.recordCephVolumeInUse(desired, holder: holder)
        await #expect {
            try await agent.volumeReconcileRestore(item)
        } throws: { error in
            if case ConvergenceError.blocked = error { true } else { false }
        }
        #expect(await storage.restores.isEmpty)

        await agent.forgetVM(holder)
        try await agent.volumeReconcileRestore(item)
        #expect(await storage.restores == ["\(snapshot.uuidString) 7 3"])
    }

    private func ceph() -> DesiredVolumeStorage {
        .ceph(
            CephVolumeStorage(
                clusterId: UUID(), fsid: UUID().uuidString, pool: "strato", namespace: "p1",
                clientName: "client.p1", monEndpoints: ["v2:127.0.0.1:3300"], credentialId: UUID(),
                keyring: "unused", messengerMode: .secure))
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
            storage: ceph(),
            source: .image(image, artifactKind: .diskImage, imageBaseVolumeId: imageBase))
        return ReconcileWorkItem(
            kind: .volume, id: id.uuidString, generation: 1, steps: [.create], target: .volume(desired))
    }
}

extension Agent {
    /// A VM without a hypervisor service, so that asking for its state fails.
    fileprivate func recordCephVolumeInUse(_ volume: DesiredVolumeState, holder: UUID) {
        desiredVolumeStates[volume.volumeID] = volume
        managedVMs[holder.uuidString] = VMManifestEntry(
            hypervisorType: .qemu,
            spec: VMSpec(cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil)).withVolumes([
                VolumeSpec(
                    volumeId: UUID(uuidString: volume.volumeID)!, deviceName: .disk(1),
                    attachment: .file(path: "/unused/disk.raw", format: .raw))
            ]))
    }

    fileprivate func forgetVM(_ id: UUID) { managedVMs[id.uuidString] = nil }

    fileprivate func installCephBackend(_ backend: any CephStorageBackend) {
        storageBackends = StorageBackendRegistry(
            local: MockStorageBackend(logger: Logger(label: "unused"), volumeStoragePath: "/unused"),
            makeCeph: { _ in backend })
    }
}
