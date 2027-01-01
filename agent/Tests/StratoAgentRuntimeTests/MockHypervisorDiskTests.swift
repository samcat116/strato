import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime

/// A simulated host reports an attached volume's I/O limits back to the control
/// plane, which waits for them before it calls the attachment finished.
@Suite("Mock hypervisor disks")
struct MockHypervisorDiskTests {
    private let vmID = UUID().uuidString
    private let bootVolume = UUID()
    private let attachment = DiskAttachment.file(path: "/volumes/data.qcow2", format: .qcow2)

    private func makeBackend() async throws -> MockHypervisorService {
        let backend = MockHypervisorService(logger: Logger(label: "mock-disk-test"), bootDelay: .zero)
        let spec = VMSpec(
            cpus: 1, memoryBytes: 512 * 1024 * 1024, boot: .disk(firmware: nil),
            volumes: [VolumeSpec(volumeId: bootVolume, deviceName: .disk(0), bootOrder: 0)])
        try await backend.createVM(
            vmId: vmID, spec: spec, imageInfo: nil, networkAttachments: [], metadata: nil, vsockCID: nil)
        return backend
    }

    @Test("A volume the VM did not start with reports its limits after it is attached")
    func attachesNewVolume() async throws {
        let backend = try await makeBackend()
        let volume = UUID().uuidString
        let limits = VolumeIOLimits(iopsTotal: 500)

        try await backend.attachDisk(
            vmId: vmID, volumeId: volume, attachment: attachment, deviceName: "disk1", readonly: false,
            blockPolicy: nil, orderedBootVolumeIds: [bootVolume.uuidString], ioLimits: limits)
        #expect(try await backend.diskIOLimits(vmId: vmID, volumeId: volume) == limits)

        // A retry of the same attachment changes the disk instead of adding a second one.
        try await backend.attachDisk(
            vmId: vmID, volumeId: volume, attachment: attachment, deviceName: "disk1", readonly: false,
            blockPolicy: nil, orderedBootVolumeIds: [bootVolume.uuidString], ioLimits: nil)
        #expect(try await backend.diskIOLimits(vmId: vmID, volumeId: volume) == VolumeIOLimits())
        #expect(try await backend.diskIOLimits(vmId: vmID, volumeId: bootVolume.uuidString) == VolumeIOLimits())
    }

    @Test("A detached volume is gone, and the others stay")
    func detachesVolume() async throws {
        let backend = try await makeBackend()
        let volume = UUID().uuidString
        try await backend.attachDisk(
            vmId: vmID, volumeId: volume, attachment: attachment, deviceName: "disk1", readonly: false,
            blockPolicy: nil, orderedBootVolumeIds: [], ioLimits: nil)

        try await backend.detachDisk(vmId: vmID, volumeId: volume, deviceName: "disk1")

        await #expect(throws: HypervisorServiceError.self) {
            try await backend.diskIOLimits(vmId: vmID, volumeId: volume)
        }
        #expect(try await backend.diskIOLimits(vmId: vmID, volumeId: bootVolume.uuidString) == VolumeIOLimits())
    }
}
