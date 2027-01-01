import Foundation
import Logging
import StratoAgentCore
import StratoShared

/// A no-op hypervisor backend that behaves like a real driver without ever
/// touching a hypervisor. It serves two purposes:
///
/// 1. A stand-in on a platform where no real driver exists: the QEMU driver is
///    libvirtd, which is Linux-only, so a macOS agent registers this instead
///    (STR-136). Such a host reports `.qemu` as *unavailable*, so nothing is
///    ever scheduled onto it — see `HypervisorProbe.qemuReport`.
/// 2. The backend behind the agent's simulation mode (`simulation_mode` in the
///    config), which lets a fleet of dummy agents be scale-tested against a
///    control plane without the compute to run real VMs.
///
/// It conforms to `HypervisorService` so the agent, tests, and every backend
/// share one code path.
///
/// Unlike a trivial stub, it tracks each VM's spec and status so it stays
/// faithful to the two behaviors the scheduler and reconciler depend on:
/// `reservedResources()` reports the real committed CPU/memory (so placement
/// actually depletes host capacity), and `getVMStatus()` reflects the last
/// lifecycle transition (so the reconciler converges instead of looping).
actor MockHypervisorService: HypervisorService {
    private let logger: Logger
    private let qemuOverheadBytes: Int64

    /// The hypervisor type this mock stands in for. Lets the mock report the
    /// same `hypervisorType` the real driver would, so routing is unaffected.
    public let hypervisorType: HypervisorType

    /// Optional artificial delays so a simulated fleet exhibits boot/shutdown
    /// latency the control plane's operation tracking has to wait out. Defaults
    /// mirror the historical mock values.
    private let bootDelay: Duration
    private let shutdownDelay: Duration

    /// VMs this mock is "managing", with the spec they were created from and
    /// their current lifecycle status. The spec drives reservation accounting;
    /// the status drives reconciliation convergence.
    private struct MockVM {
        var spec: VMSpec
        var status: VMStatus
        var realizedMemoryReservationBytes: Int64?
    }
    private var vms: [String: MockVM] = [:]

    init(
        logger: Logger,
        hypervisorType: HypervisorType = .qemu,
        qemuOverheadBytes: Int64 = WorkloadMemoryReservation.defaultQEMUOverheadBytes,
        bootDelay: Duration = .milliseconds(500),
        shutdownDelay: Duration = .milliseconds(200)
    ) {
        self.logger = logger
        self.hypervisorType = hypervisorType
        self.qemuOverheadBytes = max(0, qemuOverheadBytes)
        self.bootDelay = bootDelay
        self.shutdownDelay = shutdownDelay
        logger.warning(
            "Hypervisor running in mock mode - no real VMs will be created",
            metadata: [
                "hypervisorType": .string(hypervisorType.protocolValue)
            ])
    }

    func createVM(
        vmId: String, spec: VMSpec, imageInfo: ImageInfo?, networkAttachments: [ResolvedNetworkAttachment],
        metadata: InstanceMetadata?, vsockCID: UInt32?
    ) async throws {
        logger.info("Creating mock VM (mock mode)", metadata: ["strato.vm.id": .string(vmId)])
        vms[vmId] = MockVM(
            spec: spec,
            status: .created,
            realizedMemoryReservationBytes: initialMemoryReservation(for: spec))
    }

    func bootVM(vmId: String) async throws {
        logger.info("Booting mock VM (mock mode)", metadata: ["strato.vm.id": .string(vmId)])
        try await Task.sleep(for: bootDelay)  // Simulate boot delay
        vms[vmId]?.status = .running
    }

    func shutdownVM(vmId: String) async throws {
        logger.info("Shutting down mock VM (mock mode)", metadata: ["strato.vm.id": .string(vmId)])
        try await Task.sleep(for: shutdownDelay)  // Simulate shutdown delay
        vms[vmId]?.status = .shutdown
    }

    func rebootVM(vmId: String) async throws {
        logger.info("Rebooting mock VM (mock mode)", metadata: ["strato.vm.id": .string(vmId)])
        try await Task.sleep(for: bootDelay)  // Simulate reboot delay
        vms[vmId]?.status = .running
    }

    func pauseVM(vmId: String) async throws {
        logger.info("Pausing mock VM (mock mode)", metadata: ["strato.vm.id": .string(vmId)])
        vms[vmId]?.status = .paused
    }

    func resumeVM(vmId: String) async throws {
        logger.info("Resuming mock VM (mock mode)", metadata: ["strato.vm.id": .string(vmId)])
        vms[vmId]?.status = .running
    }

    func deleteVM(vmId: String) async throws {
        logger.info("Deleting mock VM (mock mode)", metadata: ["strato.vm.id": .string(vmId)])
        vms.removeValue(forKey: vmId)
    }

    /// A mock VM has no disk image, no seed ISO and no directory — the tracked
    /// entry `deleteVM` drops is the whole of its footprint — so there is
    /// nothing to reclaim.
    func reclaimVMDirectory(vmId: String) async {}

    func getVMStatus(vmId: String) async throws -> VMStatus {
        guard let vm = vms[vmId] else {
            throw HypervisorServiceError.vmNotFound(vmId)
        }
        return vm.status
    }

    func consoleEndpoint(vmId: String) async throws -> ConsoleEndpoint? {
        guard let vm = vms[vmId] else { return nil }
        return ConsoleEndpoint(
            serialSocketPath: "/var/run/strato/vm-\(vmId)-serial.sock",
            consoleSocketPath: "/var/run/strato/vm-\(vmId)-console.sock",
            // Only when the spec asked for one, so simulation mode reproduces
            // the real refusal for a headless VM rather than always offering a
            // display.
            vncSocketPath: vm.spec.optionalConsole?.effectiveGraphics == .vnc
                ? "/var/run/strato/vm-\(vmId)-vnc.sock" : nil
        )
    }

    func attachDisk(
        vmId: String, volumeId: String, attachment: DiskAttachment, deviceName: String,
        readonly: Bool, blockPolicy: AppliedBlockDevicePolicy?,
        orderedBootVolumeIds: [String], ioLimits: VolumeIOLimits?
    ) async throws {
        guard var vm = vms[vmId] else {
            throw HypervisorServiceError.vmNotFound(vmId)
        }
        // A volume the VM was not created with joins its spec, so that later
        // limit changes and observations find it (#2252).
        var volumes = vm.spec.volumes.values
        if !volumes.contains(where: { $0.volumeID == volumeId }) {
            volumes.append(
                VolumeSpec(
                    volumeId: try UUID(protocolString: volumeId),
                    deviceName: try VolumeDeviceName(validating: deviceName)))
        }
        for index in volumes.indices where volumes[index].volumeID == volumeId {
            volumes[index].attachment = attachment
            volumes[index].readonly = readonly
            if let ioLimits { volumes[index].ioLimits = ioLimits } else { volumes[index].clearIoLimits() }
            if let blockPolicy {
                volumes[index].appliedBlockPolicy = blockPolicy
            } else {
                volumes[index].clearAppliedBlockPolicy()
            }
        }
        vm.spec = vm.spec.withVolumes(volumes)
        vms[vmId] = vm
        logger.info(
            "Mock: attaching disk to VM (mock mode)",
            metadata: [
                "strato.vm.id": .string(vmId),
                "volumeId": .string(volumeId),
                "attachment": .string(String(describing: attachment)),
                "deviceName": .string(deviceName),
                "orderedBootVolumeIds": .string(orderedBootVolumeIds.joined(separator: ",")),
            ])
    }

    func setDiskIOLimits(vmId: String, volumeId: String, limits: VolumeIOLimits?) async throws {
        guard hypervisorType == .qemu else {
            throw HypervisorServiceError.notSupported(
                "\(hypervisorType.displayName) does not support per-volume I/O limits")
        }
        guard var vm = vms[vmId] else {
            throw HypervisorServiceError.vmNotFound(vmId)
        }
        var found = false
        let volumes = vm.spec.volumes.values.map { volume in
            guard volume.volumeID == volumeId else { return volume }
            found = true
            var updated = volume
            if let limits { updated.ioLimits = limits } else { updated.clearIoLimits() }
            return updated
        }
        guard found else {
            throw HypervisorServiceError.diskError("volume \(volumeId) is not attached")
        }
        vm.spec = vm.spec.withVolumes(volumes)
        vms[vmId] = vm
    }

    func diskIOLimits(vmId: String, volumeId: String) async throws -> VolumeIOLimits {
        guard hypervisorType == .qemu else {
            throw HypervisorServiceError.notSupported(
                "\(hypervisorType.displayName) does not report per-volume I/O limits")
        }
        guard let vm = vms[vmId] else {
            throw HypervisorServiceError.vmNotFound(vmId)
        }
        guard let volume = vm.spec.volumes.values.first(where: { $0.volumeID == volumeId }) else {
            throw HypervisorServiceError.diskError("volume \(volumeId) is not attached")
        }
        return volume.hasIoLimits ? volume.ioLimits : VolumeIOLimits()
    }

    func detachDisk(vmId: String, volumeId: String, deviceName: String) async throws {
        if var vm = vms[vmId] {
            vm.spec = vm.spec.withVolumes(vm.spec.volumes.values.filter { $0.volumeID != volumeId })
            vms[vmId] = vm
        }
        logger.info(
            "Mock: detaching disk from VM (mock mode)",
            metadata: [
                "strato.vm.id": .string(vmId),
                "volumeId": .string(volumeId),
                "deviceName": .string(deviceName),
            ])
    }

    /// Applies a sizing change to a tracked VM, so a simulated fleet's
    /// reported reservations follow resizes exactly as a real agent's do.
    func resizeVM(vmId: String, spec: VMSpec) async throws {
        guard var vm = vms[vmId] else {
            throw HypervisorServiceError.vmNotFound(vmId)
        }
        vm.spec = spec
        if hypervisorType == .qemu {
            let requested =
                VMHostReservation.forSpec(
                    spec, hypervisorType: hypervisorType, architecture: .current, qemuOverheadBytes: qemuOverheadBytes
                ).memoryBytes - qemuOverheadBytes
            vm.realizedMemoryReservationBytes = max(
                vm.realizedMemoryReservationBytes ?? 0, requested)
        }
        vms[vmId] = vm
        logger.info(
            "Mock: resized VM (mock mode)",
            metadata: [
                "strato.vm.id": .string(vmId),
                "cpus": .stringConvertible(spec.cpus),
                "memoryBytes": .stringConvertible(spec.memoryBytes),
            ])
    }

    /// Re-adopts a VM across an agent restart. Unlike real drivers there is no
    /// process to reattach — the mock simply resumes tracking the spec so the
    /// re-adopted VM keeps reserving capacity and reports as running. This lets
    /// a simulated agent restart converge exactly like a real one.
    func adoptVM(vmId: String, spec: VMSpec) async throws -> VMStatus {
        logger.info("Re-adopting mock VM (mock mode)", metadata: ["strato.vm.id": .string(vmId)])
        vms[vmId] = MockVM(
            spec: spec,
            status: .running,
            // The old mock process is not available to report the region it
            // realized before restart. Keep the requested maximum rather than
            // risk releasing part of an adopted domain's fixed reservation.
            realizedMemoryReservationBytes: hypervisorType == .qemu
                ? max(spec.memoryBytes, spec.maxMemoryBytes) : nil)
        return .running
    }

    func bootstrapWorkloadIDs() async -> Set<String>? {
        Set(vms.keys)
    }

    /// Simulation must model the same fixed QEMU hot-plug reservation as a
    /// real domain. Returning exact membership also lets agent accounting add
    /// only manifest workloads that are actually missing from this mock.
    func reservationInventory() async -> HypervisorReservationInventory? {
        let workloads = workloadReservations
        return HypervisorReservationInventory(
            reservation: workloads.values.reduce(HostReservation()) { total, workload in
                total.addingSaturating(workload)
            },
            workloadReservations: workloads)
    }

    private var reservation: HostReservation {
        workloadReservations.values.reduce(HostReservation()) { total, workload in
            total.addingSaturating(workload)
        }
    }

    private var workloadReservations: [String: HostReservation] {
        vms.mapValues { vm in
            let current = VMHostReservation.forSpec(
                vm.spec, hypervisorType: hypervisorType, architecture: .current, qemuOverheadBytes: qemuOverheadBytes)
            guard hypervisorType == .qemu else { return current }
            let fixed = vm.realizedMemoryReservationBytes ?? max(0, current.memoryBytes - qemuOverheadBytes)
            return HostReservation(
                cpus: current.cpus,
                memoryBytes: WorkloadMemoryReservation(
                    guestBytes: max(vm.spec.memoryBytes, fixed),
                    backendOverheadBytes: qemuOverheadBytes
                ).effectiveBytes)
        }
    }

    private func initialMemoryReservation(for spec: VMSpec) -> Int64? {
        guard hypervisorType == .qemu else { return nil }
        return VMHostReservation.forSpec(
            spec, hypervisorType: hypervisorType, architecture: .current, qemuOverheadBytes: qemuOverheadBytes
        ).memoryBytes - qemuOverheadBytes
    }
}
