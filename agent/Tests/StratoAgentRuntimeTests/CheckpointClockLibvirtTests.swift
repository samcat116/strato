#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import Testing

@testable import StratoAgentRuntime

/// Restores a real guest from a checkpoint, and looks at what became of its clock
/// (#2334). Only a guest agent that went through the restore itself can show that.
///
/// Opt-in, because it needs a system libvirtd with a running domain that runs a
/// guest agent and has only qcow2 disks. It rewinds that domain by a few seconds:
///
///     sudo STRATO_LIBVIRT_CHECKPOINT_DOMAIN=<name> \
///       swift test --package-path agent --filter CheckpointClockLibvirtTests
@Suite(
    "clock after a restore on a real libvirt",
    .enabled(if: ProcessInfo.processInfo.environment["STRATO_LIBVIRT_CHECKPOINT_DOMAIN"] != nil))
struct CheckpointClockLibvirtTests {
    @Test("A restored guest shows the current time")
    func restore() async throws {
        let domain = try #require(ProcessInfo.processInfo.environment["STRATO_LIBVIRT_CHECKPOINT_DOMAIN"])
        let service = LibvirtService(
            logger: Logger(label: "checkpoint-clock"), vmStoragePath: FileManager.default.temporaryDirectory.path,
            hardwareAccelerationEnabled: false, memoryOverheadBytes: 0)
        let snapshot = UUID().uuidString
        _ = try await service.checkpointVM(vmId: domain, snapshotId: snapshot)
        do {
            try await Task.sleep(for: .seconds(8))
            try await service.restoreVM(vmId: domain, snapshotId: snapshot)
            #expect(await service.setGuestClock(vmId: domain) == .set)
        } catch {
            try? await service.deleteVMCheckpoint(vmId: domain, snapshotId: snapshot)
            throw error
        }
        try await service.deleteVMCheckpoint(vmId: domain, snapshotId: snapshot)
    }
}
#endif
