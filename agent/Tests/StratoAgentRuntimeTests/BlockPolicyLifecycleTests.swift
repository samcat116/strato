import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime

private actor BlockPolicyTestStorage: CephStorageBackend {
    let attachment: DiskAttachment
    private(set) var preparationCount = 0
    private(set) var capabilityProbeCount = 0

    func prepareAttachmentForQEMU(_ attachment: DiskAttachment) { preparationCount += 1 }

    private let capabilities: StorageBlockDeviceCapabilities

    init(
        attachment: DiskAttachment,
        capabilities: StorageBlockDeviceCapabilities = .init(discardSupported: true, directIOSupported: true)
    ) {
        self.attachment = attachment
        self.capabilities = capabilities
    }

    func createVolume(volumeId: String, sizeBytes: Int64, format: DiskFormat) async throws
        -> DiskAttachment
    { attachment }
    func createVolumeFromImage(
        volumeId: String, imageInfo: ImageInfo, format: DiskFormat,
        artifactKind: ArtifactKind
    ) async throws -> DiskAttachment { attachment }
    func deleteVolume(volumeId: String) async throws {}
    func rejectVolume(volumeId: String) async throws {}
    func resizeVolume(attachment: DiskAttachment, newSizeBytes: Int64) async throws {}
    func createSnapshot(
        volumeId: String, snapshotId: String, attachment: DiskAttachment
    ) async throws -> String { "/snapshot" }
    func deleteSnapshot(volumeId: String, snapshotId: String) async throws {}
    func cloneVolume(
        sourceVolumeId: String, sourceAttachment: DiskAttachment, targetVolumeId: String
    ) async throws -> DiskAttachment { attachment }
    func volumeInfo(attachment: DiskAttachment) async throws -> VolumeInfoResult {
        VolumeInfoResult(
            actualSize: 1, virtualSize: 1, format: "qcow2", dirty: false,
            encrypted: false)
    }
    func inspectVolume(volumeId: String) async throws -> DiskAttachment? { attachment }
    func cloneImageBase(
        baseVolumeId: String, targetVolumeId: String
    ) async throws -> DiskAttachment? { attachment }
    func qemuBlockCapabilities(
        for attachment: DiskAttachment
    ) async -> StorageBlockDeviceCapabilities {
        capabilityProbeCount += 1
        return capabilities
    }
    func listVolumes() async throws -> [String: DiskAttachment] { [:] }
    func invalidateForCredentialRevocation() async {}
}

private actor BlockPolicyAttachHypervisor: HypervisorService {
    nonisolated let hypervisorType: HypervisorType = .qemu
    private var rejectAttach = true
    private var policies: [AppliedBlockDevicePolicy?] = []

    /// What reading the domain back gives as the reason, as libvirt knows no other.
    private var reasonInDomain: String?

    func allowAttach() { rejectAttach = false }
    func readBack(reason: String) { reasonInDomain = reason }
    func receivedPolicies() -> [AppliedBlockDevicePolicy?] { policies }

    func createVM(
        vmId: String, spec: VMSpec, imageInfo: ImageInfo?,
        networkAttachments: [ResolvedNetworkAttachment], metadata: InstanceMetadata?,
        vsockCID: UInt32?
    ) async throws {}
    func bootVM(vmId: String) async throws {}
    func shutdownVM(vmId: String) async throws {}
    func rebootVM(vmId: String) async throws {}
    func pauseVM(vmId: String) async throws {}
    func resumeVM(vmId: String) async throws {}
    func deleteVM(vmId: String) async throws {}
    func reclaimVMDirectory(vmId: String) async {}
    func getVMStatus(vmId: String) async throws -> VMStatus { .running }
    func consoleEndpoint(vmId: String) async throws -> ConsoleEndpoint? { nil }
    func reservationInventory() async -> HypervisorReservationInventory? { nil }
    private var liveSessionFailure: (any Error)?
    private var beforeDetachReturns: (@Sendable () async -> Void)?

    func failLiveSessionLookup(with error: any Error) { liveSessionFailure = error }
    /// Runs once, while the agent is suspended inside `detachDisk`.
    func interleaveWithDetach(_ work: @escaping @Sendable () async -> Void) { beforeDetachReturns = work }

    func hasLiveSession(vmId: String) async throws -> Bool {
        if let liveSessionFailure { throw liveSessionFailure }
        return true
    }

    func attachDisk(
        vmId: String, volumeId: String, attachment: DiskAttachment,
        deviceName: String, readonly: Bool,
        blockPolicy: AppliedBlockDevicePolicy?, orderedBootVolumeIds: [String],
        ioLimits: VolumeIOLimits?
    ) async throws {
        policies.append(blockPolicy)
        if rejectAttach {
            throw HypervisorServiceError.diskError("injected attach rejection")
        }
    }

    func diskBlockPolicy(vmId: String, volumeId: String, requestedMode: VolumeBlockMode)
        async throws -> AppliedBlockDevicePolicy
    {
        guard !rejectAttach, let policy = policies.last ?? nil else {
            throw HypervisorServiceError.diskError("disk not installed")
        }
        guard let reasonInDomain else { return policy }
        var read = policy
        read.fallbackReason = reasonInDomain
        return read
    }

    func detachDisk(vmId: String, volumeId: String, deviceName: String) async throws {
        let work = beforeDetachReturns
        beforeDetachReturns = nil
        await work?()
    }
}

extension Agent {
    fileprivate func configureBlockPolicyTest(
        vmId: String, volumeId: UUID, backend: BlockPolicyTestStorage,
        hypervisor: BlockPolicyAttachHypervisor, desired: DesiredVolumeState,
        volumeSpec: VolumeSpec
    ) {
        storageBackend = backend
        storageBackends = StorageBackendRegistry(local: backend, makeCeph: { _ in backend })
        hypervisorServices[.qemu] = hypervisor
        managedVMs[vmId] = VMManifestEntry(
            hypervisorType: .qemu,
            spec: VMSpec(
                cpus: 4, memoryBytes: 1 << 30,
                boot: .disk(firmware: nil)))
        desiredVolumeStates[volumeId.uuidString] = desired
        desiredVMVolumeSpecs[vmId] = [volumeSpec]
    }

    fileprivate func recordedBlockPolicy(vmId: String, volumeId: UUID)
        -> AppliedBlockDevicePolicy?
    {
        managedVMs[vmId]?.spec.volumes.values.first { UUID(uuidString: $0.volumeID) == volumeId }
            .flatMap { $0.hasAppliedBlockPolicy ? $0.appliedBlockPolicy : nil }
    }

    fileprivate func forgetBlockPolicyForCrashTest(vmId: String) {
        guard let entry = managedVMs[vmId] else { return }
        let pending = entry.with(
            spec: entry.spec.withVolumes(
                entry.spec.volumes.values.map { $0.withAppliedBlockPolicy(nil) }))
        managedVMs[vmId] = pending.recordingAdoption(of: pending.spec)
    }

    fileprivate func replaceBlockPolicyReason(vmId: String, with reason: String) {
        guard let entry = managedVMs[vmId] else { return }
        managedVMs[vmId] = entry.with(
            spec: entry.spec.withVolumes(
                entry.spec.volumes.values.map { volume in
                    var policy = volume.appliedBlockPolicy
                    policy.fallbackReason = reason
                    return volume.withAppliedBlockPolicy(policy)
                }))
    }

    fileprivate func attachVolumesForManifestTest(_ volumes: [VolumeSpec], vmId: String) {
        guard let entry = managedVMs[vmId] else { return }
        managedVMs[vmId] = entry.with(spec: entry.spec.withVolumes(volumes))
    }

    fileprivate func recordedVolumeIDs(vmId: String) -> [String]? {
        (managedVMs[vmId] ?? orphanedVMs[vmId])?.spec.volumes.values.map(\.volumeID)
    }

    fileprivate func forgetVMForManifestTest(vmId: String) {
        managedVMs.removeValue(forKey: vmId)
    }

    fileprivate func shutDownBlockPolicyTestResources() async throws {
        try await eventLoopGroup.shutdownGracefully()
    }
}

@Suite("QEMU block policy lifecycle")
struct BlockPolicyLifecycleTests {

    @Test(arguments: [HypervisorType.qemu, .firecracker])
    func volumePreparationUsesRequestedBackend(requested: HypervisorType) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let agent = Agent(
            agentID: "test", webSocketURL: "ws://localhost/agent/ws",
            configuration: runtimeTestConfiguration(
                path: path, hypervisorType: requested == .qemu ? .firecracker : .qemu),
            logger: Logger(label: "backend-preparation-test"))
        let id = UUID()
        let volume = VolumeSpec(volumeId: id, deviceName: .disk(0))
        let storage = BlockPolicyTestStorage(attachment: .file(path: "/unused/disk.raw", format: .raw))
        await agent.configureBlockPolicyTest(
            vmId: "test-vm", volumeId: id, backend: storage, hypervisor: BlockPolicyAttachHypervisor(),
            desired: DesiredVolumeState(
                volumeId: id, desiredStatus: .present, generation: 1, sizeBytes: 1, format: "raw"),
            volumeSpec: volume)
        do {
            let spec = try await agent.specWithRealizedVolumeAttachments(
                VMSpec(cpus: 2, memoryBytes: 1024, boot: .disk(firmware: nil), volumes: [volume]),
                vmId: "test-vm", hypervisorType: requested)
            #expect(await storage.preparationCount == (requested == .qemu ? 1 : 0))
            #expect(await storage.capabilityProbeCount == (requested == .qemu ? 1 : 0))
            #expect((spec.volumes.values.first?.hasAppliedBlockPolicy == true) == (requested == .qemu))
            try await agent.shutDownBlockPolicyTestResources()
        } catch {
            try? await agent.shutDownBlockPolicyTestResources()
            throw error
        }
    }
    @Test("hot attach publishes an active policy only after the hypervisor accepts it")
    func attachPolicyCommitsAfterSuccess() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("block-policy-attach-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let vmId = UUID().uuidString
        let volumeId = UUID()
        let attachment = DiskAttachment.file(
            path: directory.appendingPathComponent("volume.qcow2").path,
            format: .qcow2)
        let desiredAttachment = DesiredVolumeAttachment(
            vmId: UUID(uuidString: vmId)!, deviceName: .disk(1))
        let desired = DesiredVolumeState(
            volumeId: volumeId, desiredStatus: .present, generation: 1,
            sizeBytes: 1 << 30, format: "qcow2", attachment: desiredAttachment,
            blockMode: .direct)
        let volumeSpec = VolumeSpec(
            volumeId: volumeId, deviceName: .disk(1), blockMode: .direct)
        let item = ReconcileWorkItem(
            kind: .volume, id: volumeId.uuidString, generation: 1,
            steps: [.attach], target: .volume(desired))
        let backend = BlockPolicyTestStorage(attachment: attachment)
        let hypervisor = BlockPolicyAttachHypervisor()
        let agent = Agent(
            agentID: "test-agent", webSocketURL: "ws://127.0.0.1/agent/ws",
            configuration: runtimeTestConfiguration(path: directory.path, volumeStoragePath: directory.path),
            logger: Logger(label: "block-policy-attach-test"))
        await agent.configureBlockPolicyTest(
            vmId: vmId, volumeId: volumeId, backend: backend,
            hypervisor: hypervisor, desired: desired, volumeSpec: volumeSpec)

        await #expect(throws: HypervisorServiceError.self) {
            try await agent.volumeReconcileAttach(item)
        }
        #expect(await agent.recordedBlockPolicy(vmId: vmId, volumeId: volumeId) == nil)
        #expect(await hypervisor.receivedPolicies().compactMap { $0 }.last?.active == true)

        await agent.recoverBlockPolicy(vmId: vmId, volumeId: volumeId)
        #expect(await agent.recordedBlockPolicy(vmId: vmId, volumeId: volumeId) == nil)

        await hypervisor.allowAttach()
        try await agent.volumeReconcileAttach(item)

        let applied = try #require(
            await agent.recordedBlockPolicy(vmId: vmId, volumeId: volumeId))
        #expect(applied.active)
        #expect(applied.cacheMode == BlockDeviceCacheMode.none)
        #expect(applied.ioMode == .ioUring)
        #expect(await hypervisor.receivedPolicies().count == 2)

        // Simulate a manifest saved before attachment, followed by process
        // loss after libvirt installed the disk. Adoption must not invent a
        // conservative policy, and observation must recover without reattach.
        await agent.forgetBlockPolicyForCrashTest(vmId: vmId)
        #expect(await agent.recordedBlockPolicy(vmId: vmId, volumeId: volumeId) == nil)
        await agent.recoverBlockPolicy(vmId: vmId, volumeId: volumeId)
        #expect(await agent.recordedBlockPolicy(vmId: vmId, volumeId: volumeId) == applied)
        #expect(await hypervisor.receivedPolicies().count == 2)

        try await agent.shutDownBlockPolicyTestResources()
    }

    @Test("A hot-attached Ceph volume keeps the backend's reason, also when it is read back")
    func cephReason() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("block-policy-ceph-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let (vmID, volumeID) = (UUID(), UUID())
        let vmId = vmID.uuidString
        let desired = DesiredVolumeState(
            volumeId: volumeID, desiredStatus: .present, generation: 1, sizeBytes: 1 << 30, format: "raw",
            attachment: DesiredVolumeAttachment(vmId: vmID, deviceName: .disk(1)), blockMode: .direct)
        let hypervisor = BlockPolicyAttachHypervisor()
        await hypervisor.allowAttach()
        let generic = "rotation; \(DomainDiskInventory.directModeNotInstalled)"
        await hypervisor.readBack(reason: generic)
        let agent = Agent(
            agentID: "test-agent", webSocketURL: "ws://127.0.0.1/agent/ws",
            configuration: runtimeTestConfiguration(path: directory.path, volumeStoragePath: directory.path),
            logger: Logger(label: "block-policy-ceph-test"))
        await agent.configureBlockPolicyTest(
            vmId: vmId, volumeId: volumeID,
            backend: BlockPolicyTestStorage(
                attachment: .rbd(
                    pool: "volumes", image: "strato-volume-1", namespace: "project-a", user: "strato-project",
                    monEndpoints: ["v2:mon.example:3300"], clusterId: UUID(), credentialId: UUID(),
                    configPath: "/unused/ceph.conf"),
                capabilities: .init(
                    discardSupported: true, directIOSupported: false, directIOUnavailableReason: "native RBD")),
            hypervisor: hypervisor, desired: desired,
            volumeSpec: VolumeSpec(volumeId: volumeID, deviceName: .disk(1), blockMode: .direct))
        func reason() async -> String? {
            await agent.recordedBlockPolicy(vmId: vmId, volumeId: volumeID)?.fallbackReason
        }

        try await agent.volumeReconcileAttach(
            ReconcileWorkItem(
                kind: .volume, id: volumeID.uuidString, generation: 1, steps: [.attach], target: .volume(desired)))
        let attached = try #require(await reason())
        #expect(attached.contains("direct I/O disabled: native RBD"))

        // After a crash between the attachment and its record.
        await agent.forgetBlockPolicyForCrashTest(vmId: vmId)
        await agent.recoverBlockPolicy(vmId: vmId, volumeId: volumeID)
        #expect(await reason() == attached)

        // One that an earlier agent recorded.
        await agent.replaceBlockPolicyReason(vmId: vmId, with: generic)
        await agent.recoverBlockPolicy(vmId: vmId, volumeId: volumeID)
        #expect(await reason() == attached)
        try await agent.shutDownBlockPolicyTestResources()
    }
}

@Suite("Volume attachment record")
struct VolumeAttachmentRecordTests {
    private struct Fixture {
        let agent: Agent
        let hypervisor: BlockPolicyAttachHypervisor
        let vmId = UUID().uuidString
        let volumeId = UUID()
        let directory: URL
        let attachment: DiskAttachment

        init() async throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("volume-attachment-record-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            attachment = .file(path: directory.appendingPathComponent("volume.qcow2").path, format: .qcow2)
            hypervisor = BlockPolicyAttachHypervisor()
            agent = Agent(
                agentID: "test-agent", webSocketURL: "ws://127.0.0.1/agent/ws",
                configuration: runtimeTestConfiguration(path: directory.path, volumeStoragePath: directory.path),
                logger: Logger(label: "volume-attachment-record-test"))
            await hypervisor.allowAttach()
        }

        var desired: DesiredVolumeState {
            DesiredVolumeState(
                volumeId: volumeId, desiredStatus: .present, generation: 1,
                sizeBytes: 1 << 30, format: "qcow2",
                attachment: DesiredVolumeAttachment(vmId: UUID(uuidString: vmId)!, deviceName: .disk(1)))
        }

        func configure() async {
            await agent.configureBlockPolicyTest(
                vmId: vmId, volumeId: volumeId, backend: BlockPolicyTestStorage(attachment: attachment),
                hypervisor: hypervisor, desired: desired,
                volumeSpec: VolumeSpec(volumeId: volumeId, deviceName: .disk(1)))
        }

        func tearDown() async {
            try? await agent.shutDownBlockPolicyTestResources()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @Test("An attach whose domain lookup fails records nothing and is not reported as done")
    func failedLookupIsNotAMissingDomain() async throws {
        let fixture = try await Fixture()
        await fixture.configure()
        await fixture.hypervisor.failLiveSessionLookup(with: HypervisorServiceError.timeout("libvirt-lookup"))
        let item = ReconcileWorkItem(
            kind: .volume, id: fixture.volumeId.uuidString, generation: 1,
            steps: [.attach], target: .volume(fixture.desired))

        await #expect(throws: HypervisorServiceError.self) {
            try await fixture.agent.volumeReconcileAttach(item)
        }
        // Nothing recorded: the planner reads a record as "attached", and the
        // disk is in no domain.
        #expect(await fixture.agent.recordedVolumeIDs(vmId: fixture.vmId) == [])
        #expect(await fixture.hypervisor.receivedPolicies().isEmpty)
        await fixture.tearDown()
    }

    @Test("Two detaches from one VM that interleave both leave the manifest")
    func interleavedDetachesBothLand() async throws {
        let fixture = try await Fixture()
        await fixture.configure()
        let other = UUID()
        await fixture.agent.attachVolumesForManifestTest(
            [
                VolumeSpec(volumeId: fixture.volumeId, deviceName: .disk(1), attachment: fixture.attachment),
                VolumeSpec(volumeId: other, deviceName: .disk(2), attachment: fixture.attachment),
            ], vmId: fixture.vmId)
        let agent = fixture.agent
        let vmId = fixture.vmId
        await fixture.hypervisor.interleaveWithDetach {
            try? await agent.detachVolumeFromVM(volumeId: other.uuidString, vmId: vmId, deviceName: "disk2")
        }

        try await agent.detachVolumeFromVM(
            volumeId: fixture.volumeId.uuidString, vmId: vmId, deviceName: "disk1")

        #expect(await agent.recordedVolumeIDs(vmId: vmId) == [])
        await fixture.tearDown()
    }

    @Test("A detach does not bring back a VM that was deleted while it waited")
    func detachDoesNotResurrectADeletedVM() async throws {
        let fixture = try await Fixture()
        await fixture.configure()
        await fixture.agent.attachVolumesForManifestTest(
            [VolumeSpec(volumeId: fixture.volumeId, deviceName: .disk(1), attachment: fixture.attachment)],
            vmId: fixture.vmId)
        let agent = fixture.agent
        let vmId = fixture.vmId
        await fixture.hypervisor.interleaveWithDetach { await agent.forgetVMForManifestTest(vmId: vmId) }

        try await agent.detachVolumeFromVM(
            volumeId: fixture.volumeId.uuidString, vmId: vmId, deviceName: "disk1")

        #expect(await agent.recordedVolumeIDs(vmId: vmId) == nil)
        await fixture.tearDown()
    }
}
