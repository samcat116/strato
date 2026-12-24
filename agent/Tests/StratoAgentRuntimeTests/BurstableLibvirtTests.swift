#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import StratoAgentKit
import StratoShared
import Testing

@testable import StratoAgentRuntime

/// Drives a burstable VM through a real libvirt and systemd, and reads its limits
/// back from the kernel. Neither can be faked usefully: where the limits land is
/// decided by libvirt and systemd-machined between them.
///
/// Opt-in, because it needs root, a system libvirtd on a systemd host and a
/// kernel the guest can boot. The guest needs no disk contents or network, so any
/// distribution kernel will do:
///
///     sudo STRATO_LIBVIRT_BURSTABLE_KERNEL=/boot/vmlinuz \
///       swift test --package-path agent --filter BurstableLibvirtTests
///
/// It creates one VM under a random id and deletes it again.
@Suite(
    "burstable limits on a real libvirt", .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["STRATO_LIBVIRT_BURSTABLE_KERNEL"] != nil))
struct BurstableLibvirtTests {
    private static let mebibyte: Int64 = 1 << 20
    private static let overheadBytes = 128 * mebibyte

    // Short, because UNIX socket paths below it must fit in 107 bytes.
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("strato-" + UUID().uuidString.prefix(8)).path
    private let id = UUID().uuidString

    private func service(overheadBytes: Int64 = Self.overheadBytes) async -> LibvirtService {
        let service = LibvirtService(
            logger: Logger(label: "burstable-libvirt"), vmStoragePath: root,
            hardwareAccelerationEnabled: FileManager.default.fileExists(atPath: "/dev/kvm"),
            memoryOverheadBytes: overheadBytes)
        let host = BurstableHostSupport.qemu(libvirtUsable: true)
        #expect(host.unavailabilityReason == nil)
        await service.setBurstableEnforcement(host.enforcement)
        return service
    }

    private func resourceClass(revision: Int64 = 2, weight: Int = 100) throws -> WorkloadResourceClassSnapshot {
        try WorkloadResourceClassSnapshot(
            classID: WorkloadResourceClassSnapshot.burstableID,
            siteID: try #require(UUID(uuidString: "00000000-0000-0000-0000-0000000000a1")), revision: revision,
            policy: try WorkloadResourceClassPolicy(kind: .burstable, cpuWeight: weight, memoryHighPercent: 80))
    }

    private func spec(
        cpus: Int = 1, mebibytes: Int64 = 256, resourceClass: WorkloadResourceClassSnapshot,
        overheadBytes: Int64 = Self.overheadBytes
    ) throws -> VMSpec {
        let kernel = try #require(ProcessInfo.processInfo.environment["STRATO_LIBVIRT_BURSTABLE_KERNEL"])
        return VMSpec(
            cpus: cpus, maxCpus: 2, memoryBytes: mebibytes * Self.mebibyte, maxMemoryBytes: 1024 * Self.mebibyte,
            boot: .directKernel(
                kernel: kernel,
                initramfs: ProcessInfo.processInfo.environment["STRATO_LIBVIRT_BURSTABLE_INITRAMFS"],
                cmdline: ProcessInfo.processInfo.environment["STRATO_LIBVIRT_BURSTABLE_CMDLINE"]
                    ?? "console=ttyS0 panic=0"),
            volumes: [
                VolumeSpec(
                    volumeId: UUID(), deviceName: .disk(0), attachment: .file(path: root + "/disk.raw", format: .raw),
                    bootOrder: 0)
            ],
            resourceClass: resourceClass,
            admittedReservation: WorkloadAdmittedReservation(
                cpus: cpus,
                memory: WorkloadMemoryReservation(
                    guestBytes: mebibytes * Self.mebibyte, backendOverheadBytes: overheadBytes),
                policy: resourceClass.policy))
    }

    /// The limits the kernel reports, or nil unless all of them match `spec`.
    private func appliedLimits(
        _ service: LibvirtService, _ spec: VMSpec
    ) async throws -> WorkloadResourceLimitsEvidence? {
        let limits = try #require(
            try BurstableResourceLimits.plan(
                resourceClass: spec.resourceClass, guestGrantBytes: spec.memoryBytes,
                backendOverheadBytes: spec.admittedReservation.backendOverheadBytes))
        let evidence = await service.resourceLimitsEvidence(vmId: id, desired: limits)
        return evidence.enforcementAcknowledged == .available(true) ? evidence : nil
    }

    @Test("limits hold through boot, resizing, an agent restart and a new start")
    func lifecycle() async throws {
        // QEMU runs as its own user, which has to reach the disk.
        try FileManager.default.createDirectory(
            atPath: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try Data(count: Int(Self.mebibyte)).write(to: URL(fileURLWithPath: root + "/disk.raw"))
        let service = await service()
        do {
            try await exercise(service)
        } catch {
            try? await service.deleteVM(vmId: id)
            throw error
        }
        try? FileManager.default.removeItem(atPath: root)
    }

    private func exercise(_ service: LibvirtService) async throws {
        let small = try spec(resourceClass: resourceClass())
        try await service.createVM(vmId: id, spec: small)
        #expect(try await appliedLimits(service, small) == nil, "a VM that is not running has no limits to show")
        try await service.bootVM(vmId: id)
        let first = try #require(try await appliedLimits(service, small))
        #expect(first.appliedMemoryMaxBytes == .available(384 * Self.mebibyte))
        #expect(first.appliedCPUWeight == .available(100))
        #expect(first.cpuQuotaUnlimited == .available(true))

        // Growing CPU, memory and weight while the guest runs.
        let large = try spec(cpus: 2, mebibytes: 512, resourceClass: resourceClass(revision: 3, weight: 50))
        try await service.resizeVM(vmId: id, spec: large)
        let grown = try #require(try await appliedLimits(service, large))
        #expect(grown.appliedMemoryMaxBytes == .available(640 * Self.mebibyte))
        #expect(grown.appliedCPUWeight == .available(50))
        #expect(grown.ownedCgroupPath == first.ownedCgroupPath, "resizing must not restart the guest")

        // A new agent process finds the same guest with the same limits.
        let restarted = await self.service()
        #expect(try await restarted.adoptVM(vmId: id, spec: large) == .running)
        #expect(try await appliedLimits(restarted, large)?.ownedCgroupPath == first.ownedCgroupPath)

        // The operator changed the allowance for QEMU itself between two agent runs.
        // This VM keeps the one it was admitted with, through adoption and a resize.
        let retuned = await self.service(overheadBytes: 192 * Self.mebibyte)
        #expect(try await retuned.adoptVM(vmId: id, spec: large) == .running)
        #expect(try await appliedLimits(retuned, large) != nil)
        try await retuned.pauseVM(vmId: id)
        try await retuned.resumeVM(vmId: id)

        // Growth is admitted with the new allowance.
        let wider = try spec(
            cpus: 2, mebibytes: 768, resourceClass: resourceClass(revision: 3, weight: 50),
            overheadBytes: 192 * Self.mebibyte)
        try await retuned.resizeVM(vmId: id, spec: wider)
        #expect(
            try await appliedLimits(retuned, wider)?.appliedMemoryMaxBytes == .available(960 * Self.mebibyte))

        // Limits that differ from the admitted ones are put back on adoption.
        let repaired = try spec(
            cpus: 2, mebibytes: 768, resourceClass: resourceClass(revision: 3, weight: 50),
            overheadBytes: 256 * Self.mebibyte)
        #expect(try await restarted.adoptVM(vmId: id, spec: repaired) == .running)
        #expect(try await appliedLimits(restarted, repaired) != nil)

        // libvirt names the cgroup after the run, so a new start has a new one.
        try await restarted.shutdownVM(vmId: id)
        #expect(try await appliedLimits(restarted, repaired) == nil)
        try await restarted.bootVM(vmId: id)
        let second = try #require(try await appliedLimits(restarted, repaired))
        #expect(second.ownedCgroupPath != first.ownedCgroupPath)

        try await restarted.deleteVM(vmId: id)
        let path = try #require(second.ownedCgroupPath)
        #expect(!FileManager.default.fileExists(atPath: path), "deleting the VM must remove its cgroup")
    }
}
#endif
