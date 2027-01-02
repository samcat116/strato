import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime

private actor FailingVolumeInfoBackend: StorageBackend {
    private let backend: MockStorageBackend
    private var shouldFailVolumeInfo = true

    enum Failure: Sendable { case reject, changed, unknown, cancelled }
    private var failure: Failure?
    private(set) var resizeCalls = 0

    init(backend: MockStorageBackend, failure: Failure? = nil) {
        self.backend = backend
        self.failure = failure
        shouldFailVolumeInfo = failure == nil
    }

    func createVolume(
        volumeId: String, sizeBytes: Int64, format: DiskFormat
    ) async throws -> DiskAttachment {
        try await backend.createVolume(
            volumeId: volumeId, sizeBytes: sizeBytes, format: format)
    }

    func createVolumeFromImage(
        volumeId: String, imageInfo: ImageInfo, format: DiskFormat,
        artifactKind: ArtifactKind
    ) async throws -> DiskAttachment {
        try await backend.createVolumeFromImage(
            volumeId: volumeId, imageInfo: imageInfo, format: format,
            artifactKind: artifactKind)
    }

    func deleteVolume(volumeId: String) async throws {
        try await backend.deleteVolume(volumeId: volumeId)
    }

    func rejectVolume(volumeId: String) async throws {
        try await backend.rejectVolume(volumeId: volumeId)
    }

    func resizeVolume(
        attachment: DiskAttachment, newSizeBytes: Int64
    ) async throws {
        resizeCalls += 1
        if let failure {
            self.failure = nil
            switch failure {
            case .cancelled: throw CancellationError()
            case .changed: try await backend.resizeVolume(attachment: attachment, newSizeBytes: newSizeBytes)
            case .unknown: shouldFailVolumeInfo = true
            case .reject: break
            }
            throw StorageBackendError.resizeFailed("injected rejection")
        }
        try await backend.resizeVolume(
            attachment: attachment, newSizeBytes: newSizeBytes)
    }

    func createSnapshot(
        volumeId: String, snapshotId: String, attachment: DiskAttachment
    ) async throws -> String {
        try await backend.createSnapshot(
            volumeId: volumeId, snapshotId: snapshotId, attachment: attachment)
    }

    func deleteSnapshot(volumeId: String, snapshotId: String) async throws {
        try await backend.deleteSnapshot(volumeId: volumeId, snapshotId: snapshotId)
    }

    func cloneVolume(
        sourceVolumeId: String, sourceAttachment: DiskAttachment,
        targetVolumeId: String
    ) async throws -> DiskAttachment {
        try await backend.cloneVolume(
            sourceVolumeId: sourceVolumeId, sourceAttachment: sourceAttachment,
            targetVolumeId: targetVolumeId)
    }

    func volumeInfo(attachment: DiskAttachment) async throws -> VolumeInfoResult {
        if shouldFailVolumeInfo {
            shouldFailVolumeInfo = false
            throw StorageBackendError.infoFailed("injected post-publication probe failure")
        }
        return try await backend.volumeInfo(attachment: attachment)
    }

    func listVolumes() async throws -> [String: DiskAttachment] {
        try await backend.listVolumes()
    }
}

@Suite("volume materialization admission")
struct VolumeMaterializationAdmissionTests {
    private let gib: Int64 = 1_073_741_824

    @Test(
        "Only confirmed unchanged offline failures release space for another volume",
        arguments: [FailingVolumeInfoBackend.Failure.reject, .changed, .unknown, .cancelled])
    fileprivate func failedResize(_ failure: FailingVolumeInfoBackend.Failure) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let logger = Logger(label: "resize-admission")
        let path = root.appendingPathComponent("volumes").path
        let storage = MockStorageBackend(logger: logger, volumeStoragePath: path)
        let backend = FailingVolumeInfoBackend(backend: storage, failure: failure)
        let agent = Agent(
            agentID: "hv-03", webSocketURL: "ws://127.0.0.1:8080/agent",
            configuration: runtimeTestConfiguration(
                path: root.appendingPathComponent("vms").path, volumeStoragePath: path,
                simulation: SimulationConfig(enabled: true, diskGB: 30)), logger: logger)
        await agent.installStorageBackendForAdmissionTest(backend)
        let first = UUID()
        let second = UUID()
        let disk = try await backend.createVolume(volumeId: first.uuidString, sizeBytes: gib, format: .qcow2)
        _ = try await backend.createVolume(volumeId: second.uuidString, sizeBytes: gib, format: .qcow2)
        func resize(_ id: UUID) async throws {
            let desired = DesiredVolumeState(
                volumeId: id, desiredStatus: .present, generation: 2, sizeBytes: 18 * gib, format: "qcow2")
            try await agent.performVolume(
                .resize,
                item: ReconcileWorkItem(
                    kind: .volume, id: id.uuidString, generation: 2, steps: [.resize], target: .volume(desired)))
        }
        if failure == .cancelled {
            await #expect(throws: CancellationError.self) { try await resize(first) }
        } else {
            await #expect(throws: StorageBackendError.self) { try await resize(first) }
        }
        let state = await agent.volumeAdmissionStateForTest(first.uuidString)
        #expect(state.committedSize == (failure == .reject ? gib : 18 * gib))
        #expect(state.provisionalDiskBytes == 0)
        if failure == .reject {
            try await resize(second)
        } else {
            await #expect(throws: HostCapacityAdmissionError.self) { try await resize(second) }
        }
        let calls = await backend.resizeCalls
        await agent.seedConflictingHolders(first, disk: disk)
        do {
            try await resize(first)
            Issue.record("grew a disk with multiple holders")
        } catch ConvergenceError.blocked(let reason) {
            #expect(reason.contains("multiple attachments"))
        }
        #expect(await backend.resizeCalls == calls)
    }

    @Test("Volume reconciliation remeasures after lost reports and charges only admitted growth")
    func staleResize() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("volume-materialization-admission-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let logger = Logger(label: "volume-materialization-admission-test")
        let backend = MockStorageBackend(
            logger: logger,
            volumeStoragePath: root.appendingPathComponent("volumes").path)
        let agent = Agent(
            agentID: "hv-03",
            webSocketURL: "ws://127.0.0.1:8080/agent",
            configuration: runtimeTestConfiguration(
                path: root.appendingPathComponent("vms").path,
                volumeStoragePath: root.appendingPathComponent("volumes").path,
                simulation: SimulationConfig(enabled: true, diskGB: 30)),
            logger: logger)
        await agent.installStorageBackendForAdmissionTest(backend)

        let volumeId = UUID()
        let disk = try await backend.createVolume(volumeId: volumeId.uuidString, sizeBytes: gib, format: .qcow2)
        func resize(_ bytes: Int64) async throws {
            let desired = DesiredVolumeState(
                volumeId: volumeId, desiredStatus: .present, generation: 2, sizeBytes: bytes, format: "qcow2")
            try await agent.performVolume(
                .resize,
                item: ReconcileWorkItem(
                    kind: .volume, id: volumeId.uuidString, generation: 2, steps: [.resize], target: .volume(desired)))
        }
        try await resize(2 * gib)
        // Model a completed grow with the agent's cache still at 2 GiB.
        try await backend.resizeVolume(attachment: disk, newSizeBytes: 4 * gib)
        await #expect(throws: ConvergenceError.self) { try await resize(3 * gib) }
        try await resize(4 * gib)
        await #expect(throws: HostCapacityAdmissionError.self) { try await resize(40 * gib) }
        #expect(try await backend.volumeInfo(attachment: disk).virtualSize == 4 * gib)
        let state = await agent.volumeAdmissionStateForTest(volumeId.uuidString)
        #expect(state.virtualSize == 4 * gib)
        #expect(state.committedSize == 4 * gib)
        #expect(state.provisionalDiskBytes == 0)
    }

    @Test("an inherited size rejected after materialization is rolled back")
    func rejectedInheritedSizeIsRolledBack() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("volume-materialization-admission-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let logger = Logger(label: "volume-materialization-admission-test")
        let backend = MockStorageBackend(
            logger: logger,
            volumeStoragePath: root.appendingPathComponent("volumes").path)
        let agent = Agent(
            agentID: "hv-03",
            webSocketURL: "ws://127.0.0.1:8080/agent",
            configuration: runtimeTestConfiguration(
                path: root.appendingPathComponent("vms").path,
                volumeStoragePath: root.appendingPathComponent("volumes").path,
                simulation: SimulationConfig(enabled: true, diskGB: 30)),
            logger: logger)
        await agent.installStorageBackendForAdmissionTest(backend)

        let volumeId = UUID()
        let imageInfo = ImageInfo(
            imageId: UUID(),
            projectId: UUID(),
            architecture: .x86_64,
            artifacts: [
                ArtifactInfo(
                    kind: .diskImage,
                    filename: "oversized.qcow2",
                    checksum: String(repeating: "d", count: 64),
                    size: 40 * gib,
                    downloadURL: "https://example.invalid/oversized.qcow2")
            ])
        let desired = DesiredVolumeState(
            volumeId: volumeId,
            desiredStatus: .present,
            generation: 1,
            sizeBytes: 10 * gib,
            format: DiskFormat.qcow2.protocolValue,
            source: DesiredVolumeSource(
                kind: DesiredVolumeSource.image,
                imageInfo: imageInfo,
                artifactKind: .diskImage))
        let item = ReconcileWorkItem(
            kind: .volume,
            id: volumeId.uuidString,
            generation: desired.generation,
            steps: [.create],
            target: .volume(desired))

        do {
            try await agent.volumeReconcileCreate(item)
            Issue.record("expected inherited virtual size to exceed host disk")
        } catch let error as HostCapacityAdmissionError {
            #expect(error.resource == .disk)
            #expect(error.failureClassification == .permanent)
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        #expect(try await backend.listVolumes().isEmpty)
        let state = await agent.volumeAdmissionStateForTest(volumeId.uuidString)
        #expect(state.virtualSize == nil)
        #expect(state.committedSize == nil)
        #expect(state.provisionalDiskBytes == 0)
    }

    @Test("a post-publication size probe failure rejects the materialized volume")
    func failedSizeProbeRejectsMaterializedVolume() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("volume-materialization-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let logger = Logger(label: "volume-materialization-probe-test")
        let persistedBackend = MockStorageBackend(
            logger: logger,
            volumeStoragePath: root.appendingPathComponent("volumes").path)
        let backend = FailingVolumeInfoBackend(backend: persistedBackend)
        let agent = Agent(
            agentID: "hv-03",
            webSocketURL: "ws://127.0.0.1:8080/agent",
            configuration: runtimeTestConfiguration(
                path: root.appendingPathComponent("vms").path,
                volumeStoragePath: root.appendingPathComponent("volumes").path,
                simulation: SimulationConfig(enabled: true, diskGB: 100)),
            logger: logger)
        await agent.installStorageBackendForAdmissionTest(backend)

        let volumeId = UUID()
        let imageInfo = ImageInfo(
            imageId: UUID(),
            projectId: UUID(),
            architecture: .x86_64,
            artifacts: [
                ArtifactInfo(
                    kind: .diskImage,
                    filename: "probe-failure.qcow2",
                    checksum: String(repeating: "e", count: 64),
                    size: 40 * gib,
                    downloadURL: "https://example.invalid/probe-failure.qcow2")
            ])
        let desired = DesiredVolumeState(
            volumeId: volumeId,
            desiredStatus: .present,
            generation: 1,
            sizeBytes: 10 * gib,
            format: DiskFormat.qcow2.protocolValue,
            source: DesiredVolumeSource(
                kind: DesiredVolumeSource.image,
                imageInfo: imageInfo,
                artifactKind: .diskImage))
        let item = ReconcileWorkItem(
            kind: .volume,
            id: volumeId.uuidString,
            generation: desired.generation,
            steps: [.create],
            target: .volume(desired))

        await #expect(throws: StorageBackendError.self) {
            try await agent.volumeReconcileCreate(item)
        }

        #expect(try await persistedBackend.listVolumes().isEmpty)
        let state = await agent.volumeAdmissionStateForTest(volumeId.uuidString)
        #expect(state.virtualSize == nil)
        #expect(state.committedSize == nil)
        #expect(state.provisionalDiskBytes == 0)
    }
}

extension Agent {
    fileprivate func seedConflictingHolders(_ id: UUID, disk: DiskAttachment) {
        let entry = VMManifestEntry(
            hypervisorType: .qemu,
            spec: VMSpec(
                cpus: 1, memoryBytes: 1024, boot: .disk(firmware: nil),
                volumes: [VolumeSpec(volumeId: id, deviceName: .disk(0), attachment: disk)]))
        managedVMs[UUID().uuidString] = entry
        orphanedVMs[UUID().uuidString] = entry
    }

    fileprivate func installStorageBackendForAdmissionTest(_ backend: any StorageBackend) {
        storageBackend = backend
        storageBackends = StorageBackendRegistry(
            local: backend,
            makeCeph: { _ in fatalError("Ceph is not used by this test") })
    }

    fileprivate func volumeAdmissionStateForTest(
        _ volumeId: String
    ) -> (virtualSize: Int64?, committedSize: Int64?, provisionalDiskBytes: Int64) {
        (
            volumeSizes[volumeId],
            volumeCommittedSizes[volumeId],
            capacityAdmissionLedger.provisionalReservation.diskBytes
        )
    }
}
