import Foundation
import Testing
@testable import StratoShared

@Suite("Resource enforcement wire contract")
struct ResourceEnforcementSnapshotTests {
    @Test func placementAmountsRoundTripWithExplicitZero() throws {
        var vm = ObservedVMState(vmId: UUID(), status: .unknown, observedGeneration: 0)
        #expect(try throughProtobuf(vm).hasAccountedCpuMicroUnits == false)
        vm.accountedCpuMicroUnits = 0
        vm.accountedMemoryBytes = 123
        var sandbox = ObservedSandboxState(sandboxId: UUID(), status: .running, observedGeneration: 1)
        sandbox.accountedCpuMicroUnits = 250_000
        sandbox.accountedMemoryBytes = 456
        var volume = ObservedVolumeState(volumeId: UUID(), present: true, observedGeneration: 1)
        volume.accountedDiskBytes = 789
        #expect(try throughProtobuf(vm) == vm)
        #expect(try throughProtobuf(sandbox) == sandbox)
        #expect(try throughProtobuf(volume) == volume)
    }

    @Test func snapshotRoundTripPreservesAppliedIdentityAndAccounting() throws {
        let snapshot = try WorkloadResourceClassSnapshot(
            classID: WorkloadResourceClassSnapshot.burstableID, siteID: UUID(), revision: 3, policy: .burstable)
        let ledger = WorkloadAdmittedReservation(
            cpus: 2, memory: .init(guestBytes: 16384, backendOverheadBytes: 4096), policy: snapshot._jsonPolicy)
        let limits = try snapshot._jsonPolicy.runtimeLimits(guestBytes: 16384, backendOverheadBytes: 4096)
        let ack = WorkloadEnforcementAcknowledgement(
            kind: .vm, workloadId: UUID(), appliedGeneration: 7, resourceClass: snapshot, backend: .qemuVM,
            accountedReservation: ledger, runtimeGuestBytes: 16384, pageSizeBytes: 4096,
            desiredLimits: limits, appliedLimits: try limits.aligned(pageSizeBytes: 4096),
            cpuQuotaUnlimited: true, ownershipVerified: true)
        let report = ResourceEnforcementSnapshot(
            agentBootID: UUID(), sequence: 12, sampledAt: Date(), inventoryComplete: true, acknowledgements: [ack])
        let decoded = try throughProtobuf(report)
        #expect(decoded == report)
    }
}
