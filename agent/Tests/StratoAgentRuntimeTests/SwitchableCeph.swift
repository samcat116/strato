import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore
@testable import StratoAgentRuntime

/// A Ceph pool with one volume, whose cluster can fail its reads or leave them hanging.
actor SwitchableCeph: CephStorageBackend {
    let path: String
    let attachment: DiskAttachment
    private var answering = true
    private(set) var failedReads = 0
    private var silent = false
    private var hanging: [CheckedContinuation<Void, Never>] = []
    var hangingReads: Int { hanging.count }

    init(path: String) {
        self.path = path
        attachment = .file(path: path, format: .raw)
    }

    func setAnswering(_ answering: Bool) { self.answering = answering }

    /// Reads started while the cluster is silent end when it no longer is.
    func setSilent(_ silent: Bool) {
        self.silent = silent
        guard !silent else { return }
        hanging.forEach { $0.resume() }
        hanging = []
    }

    private func read<Value: Sendable>(_ value: Value) async throws -> Value {
        if silent { await withCheckedContinuation { hanging.append($0) } }
        guard answering else {
            failedReads += 1
            throw StorageBackendError.infoFailed("the cluster does not answer")
        }
        return value
    }

    func inspectVolume(volumeId _: String) async throws -> DiskAttachment? { try await read(attachment) }
    func volumeInfo(attachment _: DiskAttachment) async throws -> VolumeInfoResult {
        try await read(
            VolumeInfoResult(actualSize: 0, virtualSize: 1024, format: "raw", dirty: false, encrypted: false))
    }

    func listVolumes() async throws -> [String: DiskAttachment] { throw StorageBackendError.infoFailed("unused") }
    func createVolume(volumeId _: String, sizeBytes _: Int64, format _: DiskFormat) async throws -> DiskAttachment {
        attachment
    }
    func createVolumeFromImage(
        volumeId _: String, imageInfo _: ImageInfo, format _: DiskFormat, artifactKind _: ArtifactKind
    ) async throws -> DiskAttachment { attachment }
    func cloneImageBase(baseVolumeId _: String, targetVolumeId _: String) async throws -> DiskAttachment? { nil }
    func cloneVolume(
        sourceVolumeId _: String, sourceAttachment _: DiskAttachment, targetVolumeId _: String
    ) async throws -> DiskAttachment { attachment }
    func deleteVolume(volumeId _: String) async throws {}
    func rejectVolume(volumeId _: String) async throws {}
    func resizeVolume(attachment _: DiskAttachment, newSizeBytes _: Int64) async throws {}
    func createSnapshot(
        volumeId _: String, snapshotId _: String, attachment _: DiskAttachment
    ) async throws -> String { "" }
    func deleteSnapshot(volumeId _: String, snapshotId _: String) async throws {}
    func invalidateForCredentialRevocation() async {}
}

extension Agent {
    /// A volume in a Ceph pool that this host is told to hold.
    func addCephVolume(_ ceph: SwitchableCeph) throws -> VolumeSpec {
        let desired = try ceph.createDesiredVolume()
        desiredVolumeStates[desired.volumeID] = desired
        hasReceivedDesiredVolumes = true
        return VolumeSpec(
            volumeId: try UUID(protocolString: desired.volumeID), deviceName: .disk(1), attachment: ceph.attachment)
    }
}

extension SwitchableCeph {
    /// Creates the volume in the pool, without telling an agent about it.
    nonisolated func createDesiredVolume() throws -> DesiredVolumeState {
        #expect(FileManager.default.createFile(atPath: path, contents: Data()))
        return DesiredVolumeState(
            volumeId: UUID(), desiredStatus: .present, generation: 1, sizeBytes: 1024, format: "raw",
            storage: .ceph(
                CephVolumeStorage(
                    clusterId: UUID(), fsid: UUID().uuidString, pool: "strato", namespace: "p1",
                    clientName: "client.p1", monEndpoints: ["v2:127.0.0.1:3300"], credentialId: UUID(),
                    keyring: "unused", messengerMode: .secure)))
    }
}
