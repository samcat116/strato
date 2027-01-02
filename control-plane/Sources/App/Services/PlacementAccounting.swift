import Fluent
import Foundation
import StratoShared

/// Inventory membership is progress, not proof of a charge. These amounts
/// come from the same fenced sweep as the net capacity. A missing amount
/// (including a report from an older producer) supplies no credit.
struct PlacementAccounting {
    struct Entry {
        let kind: WorkloadKind
        let amount: ReservationAmounts
        let settledGeneration: Int64
    }

    private let qemuOverheadBytes: Int64
    private var entries: [UUID: Entry] = [:]
    private var total = ReservationAmounts.zero

    private mutating func record(_ id: String, _ entry: Entry) -> Bool {
        guard let uuid = UUID(uuidString: id), entries[uuid] == nil,
            entry.amount.cpuMicroUnits >= 0, entry.amount.memory >= 0, entry.amount.disk >= 0
        else { return false }
        entries[uuid] = entry
        total = total.addingClamped(entry.amount)
        return true
    }

    init?(_ report: ObservedStateReport) {
        qemuOverheadBytes = report.resources.memoryAccounting.qemuOverheadBytes
        for vm in report.vms.values {
            guard vm.accountedCpuMicroUnits >= 0,
                record(
                    vm.vmID,
                    Entry(
                        kind: .vm,
                        amount: .init(
                            memory: vm.accountedMemoryBytes, disk: 0, cpuMicroUnits: vm.accountedCpuMicroUnits),
                        settledGeneration: vm.hasConvergencePhase || vm.hasLastError || vm.hasFailedGeneration
                            || ![.running, .shutdown, .paused, .created].contains(vm.status)
                            ? 0 : vm.observedGeneration))
            else { return nil }
        }
        for sandbox in report.sandboxes.values {
            guard sandbox.accountedCpuMicroUnits >= 0,
                record(
                    sandbox.sandboxID,
                    Entry(
                        kind: .sandbox,
                        amount: .init(
                            memory: sandbox.accountedMemoryBytes, disk: 0,
                            cpuMicroUnits: sandbox.accountedCpuMicroUnits),
                        settledGeneration:
                            sandbox.hasConvergencePhase || sandbox.hasLastError || sandbox.hasFailedGeneration
                            ? 0 : sandbox.observedGeneration))
            else { return nil }
        }
        for volume in report.volumes.values {
            guard
                record(
                    volume.volumeID,
                    Entry(
                        kind: .volume, amount: .init(memory: 0, disk: volume.accountedDiskBytes),
                        settledGeneration: volume.present ? volume.observedGeneration : 0))
            else { return nil }
        }
        let resources = report.resources
        let cpu = WorkloadResourceClassPolicy.guaranteed.cpuMicroUnits(cpus: Int(resources.totalCpu))
        // The agent reports zero free CPU or disk also when more is promised
        // than the host has. Zero then says nothing about the sum.
        guard
            resources.availableCpuMicroUnits == 0
                || total.cpuMicroUnits <= cpu - resources.availableCpuMicroUnits,
            total.memory <= resources.memoryAccounting.workloadEffectiveBytes,
            resources.availableDisk >= 0, resources.totalDisk >= resources.availableDisk,
            resources.availableDisk == 0 || total.disk <= resources.totalDisk - resources.availableDisk
        else { return nil }
    }

    func remaining(_ original: PlacementCommitment) -> PlacementCommitment? {
        var claim = original
        let compute = entries[claim.workloadID]
        let volume = claim.bootVolumeID.flatMap { entries[$0] }
        let used = compute?.kind == claim.kind ? (compute?.amount ?? .zero) : .zero
        let disk = volume?.kind == .volume ? (volume?.amount.disk ?? 0) : 0
        let promised = claim.promised
        claim.uncovered = ReservationAmounts(
            memory: max(0, promised.memory - used.memory), disk: max(0, promised.disk - disk),
            cpuMicroUnits: max(0, promised.cpuMicroUnits - used.cpuMicroUnits))

        // A provisional amount can vanish on failure. Retire only settled
        // dimensions, independently of the local boot volume's progress.
        let settled =
            (compute?.settledGeneration ?? 0) >= max(1, claim.generation)
            && claim.uncovered.memory == 0 && claim.uncovered.cpuMicroUnits == 0
        let materialized = (volume?.settledGeneration ?? 0) > 0 && claim.uncovered.disk == 0
        claim.promised = ReservationAmounts(
            memory: settled ? 0 : promised.memory, disk: materialized ? 0 : promised.disk,
            cpuMicroUnits: settled ? 0 : promised.cpuMicroUnits)
        return claim.promised == .zero ? nil : claim
    }

    /// A stopped VM can shrink before its first create settles. A newer
    /// generation alone proves nothing: match the current owner, generation
    /// and full effective sizing. Burstable grants retain their original price.
    private func coveredResizes(
        _ placements: [PlacementCommitment], agentID: UUID, architecture: CPUArchitecture?, on db: any Database
    ) async throws -> Set<UUID> {
        let ids = placements.compactMap { claim -> UUID? in
            guard claim.kind == .vm, let entry = entries[claim.workloadID], entry.kind == .vm,
                entry.settledGeneration > max(0, claim.generation),
                entry.amount.cpuMicroUnits > 0, entry.amount.memory > 0,
                entry.amount.cpuMicroUnits < claim.promised.cpuMicroUnits || entry.amount.memory < claim.promised.memory
            else { return nil }
            return claim.workloadID
        }
        guard !ids.isEmpty else { return [] }
        let vms = try await VM.query(on: db).filter(\.$id ~~ ids)
            .filter(\.$hypervisorId == agentID.uuidString)
            .field(\.$id).field(\.$generation).field(\.$desiredStatus).field(\.$hypervisorType)
            .field(\.$resourceClass).field(\.$admittedReservation).field(\.$cpu).field(\.$memory).field(\.$maxMemory)
            .all()
        var covered = Set<UUID>()
        for vm in vms {
            guard let id = vm.id, let entry = entries[id], entry.settledGeneration == vm.generation,
                vm.desiredStatus != .absent, (vm.resourceClass?.policy.kind ?? .guaranteed) == .guaranteed,
                vm.hypervisorType != .qemu || architecture != nil
            else { continue }
            let cpu = WorkloadResourceClassPolicy.guaranteed.cpuMicroUnits(cpus: vm.cpu)
            let memory = WorkloadMemoryReservation.vm(
                memoryBytes: vm.memory, maxMemoryBytes: vm.maxMemory, hypervisorType: vm.hypervisorType,
                architecture: architecture ?? .current, qemuOverheadBytes: qemuOverheadBytes)
            guard entry.amount.cpuMicroUnits >= max(cpu, vm.admittedReservation?.cpuMicroUnits ?? 0),
                entry.amount.memory >= max(memory.effectiveBytes, vm.admittedReservation?.effectiveMemoryBytes ?? 0)
            else { continue }
            covered.insert(id)
        }
        return covered
    }

    /// Only absence on both sides ends an unfulfilled promise. Batch the
    /// ownership check for all placements still missing from this inventory.
    func reconcile(
        _ placements: [PlacementCommitment], agentID: UUID, architecture: CPUArchitecture?, on db: any Database
    ) async throws
        -> [PlacementCommitment]
    {
        // A migration disk has no serving replica here until ARRIVED. Keep
        // charging it through empty inventories and failed preparations.
        let moves = placements.compactMap(\.migrationID)
        var transferring = Set<UUID>()
        if !moves.isEmpty {
            transferring = Set(try await VMMigration.query(on: db).filter(\.$id ~~ moves)
                .filter(\.$status ~~ VMMigrationStatus.active).all(\.$id))
        }
        let diskIDs = placements.filter { $0.migrationID != nil }.map(\.workloadID)
        var local = Set<UUID>()
        if !diskIDs.isEmpty {
            local = Set(try await VolumeReplica.query(on: db).filter(\.$volume.$id ~~ diskIDs)
                .filter(\.$agentId == agentID.uuidString).all().map(\.$volume.id))
        }
        let missing = placements.filter { entries[$0.workloadID] == nil }
        let vmIDs = missing.filter { $0.kind == .vm }.map(\.workloadID)
        let sandboxIDs = missing.filter { $0.kind == .sandbox }.map(\.workloadID)
        var owned = Set<UUID>()
        if !vmIDs.isEmpty {
            let ids = try await VM.query(on: db).filter(\.$id ~~ vmIDs)
                .filter(\.$hypervisorId == agentID.uuidString).all(\.$id)
            owned.formUnion(ids)
        }
        if !sandboxIDs.isEmpty {
            let ids = try await Sandbox.query(on: db).filter(\.$id ~~ sandboxIDs)
                .filter(\.$hypervisorId == agentID.uuidString).all(\.$id)
            owned.formUnion(ids)
        }
        let resized = try await coveredResizes(placements, agentID: agentID, architecture: architecture, on: db)
        return placements.compactMap { claim in
            if let migrationID = claim.migrationID {
                if transferring.contains(migrationID) { return claim }
                return local.contains(claim.workloadID) ? remaining(claim) : nil
            }
            guard entries[claim.workloadID] != nil || owned.contains(claim.workloadID) else { return nil }
            var current = claim
            if resized.contains(claim.workloadID) {
                current.promised = .init(memory: 0, disk: claim.promised.disk)
            }
            return remaining(current)
        }
    }
}
