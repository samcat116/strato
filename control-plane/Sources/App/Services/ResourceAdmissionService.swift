import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Serializes placement and growth charges and coherent report acceptance on the
/// agent row. Callers use a transaction; no expiring key is a source of truth.
enum ResourceAdmissionService {
    static func lockedState(agentID: UUID, on db: any Database) async throws -> (Agent, AgentResourceAdmission) {
        let sql = try db.requireSQL()
        // acceptsNewWork already holds KEY SHARE. NO KEY UPDATE conflicts
        // with other admission writers without an upgrade deadlock between
        // two placements that both passed that gate.
        try await sql.raw("SELECT id FROM agents WHERE id = \(bind: agentID) FOR NO KEY UPDATE").run()
        guard let agent = try await Agent.find(agentID, on: db) else { throw Abort(.notFound) }
        let row = try await AgentResourceAdmission.find(agentID, on: db) ?? AgentResourceAdmission(agentID: agentID)
        return (agent, row)
    }

    /// Session rotation/revocation must not leave the predecessor's coherent
    /// capacity usable. Pending commitments survive until fresh proof arrives.
    /// Legacy agents without this feature have no row and retain their path.
    static func invalidateSession(agentID: UUID, on db: any Database) async throws {
        guard try await AgentResourceAdmission.find(agentID, on: db) != nil else { return }
        let (_, row) = try await lockedState(agentID: agentID, on: db)
        row.state.inventoryComplete = false
        try await row.save(on: db)
    }

    /// What a host has left. `HostRanking` computes the same in SQL to decide
    /// which hosts a placement reads first, so a change here belongs there too;
    /// `PlacementShortListTests` compares the two.
    static func capacity(agent: Agent, state: ResourceAdmissionState) -> ReservationAmounts {
        guard agent.manifestInventoryComplete != false, state.inventoryComplete != false else { return .zero }
        let raw = state.resources ?? agent.resources
        let pending = state.amounts
        let cpu = max(
            0,
            raw.hasAvailableCpuMicroUnits
                ? raw.availableCpuMicroUnits
                : WorkloadResourceClassPolicy.guaranteed.cpuMicroUnits(cpus: Int(raw.availableCpu)))
        return .init(
            memory: pending.memory >= raw.availableMemory ? 0 : raw.availableMemory - pending.memory,
            disk: pending.disk >= raw.availableDisk ? 0 : raw.availableDisk - pending.disk,
            cpuMicroUnits: pending.cpuMicroUnits >= cpu ? 0 : cpu - pending.cpuMicroUnits)
    }

    /// Lock before the final fit check. Selection may predate both a report
    /// and another assignment, even when coordination is available.
    static func stagePlacement(
        _ claim: PlacementCommitment, agentID: UUID, on db: any Database
    ) async throws -> Bool {
        let (agent, row) = try await lockedState(agentID: agentID, on: db)
        let free = capacity(agent: agent, state: row.state)
        guard agent.status == .online, !agent.cordoned,
            claim.promised.cpuMicroUnits <= free.cpuMicroUnits, claim.promised.memory <= free.memory,
            claim.promised.disk <= free.disk
        else { return false }
        var placements = row.state.placements ?? []
        guard !placements.contains(where: { $0.workloadID == claim.workloadID }) else { return false }
        placements.append(claim)
        row.state.placements = placements
        try await row.save(on: db)
        return true
    }

    /// Must run in the SAME transaction as sizing/snapshot/ledger/generation.
    static func stageGrowth(
        agentID: UUID, workloadID: UUID, generation: Int64, mutationID: UUID,
        admission: WorkloadResourceClassService.Admission, previous: WorkloadAdmittedReservation,
        backend: WorkloadResourceClassBackend, on db: any Database
    ) async throws -> (String, ReservationAmounts) {
        let (agent, row) = try await lockedState(agentID: agentID, on: db)
        let amount = admission.additionalReservation(over: previous)
        let available = capacity(agent: agent, state: row.state)
        guard generation > 0, amount.cpuMicroUnits <= available.cpuMicroUnits, amount.memory <= available.memory else {
            throw Abort(
                .conflict,
                reason: "Agent `\(agent.name)` has \(Self.cpus(available.cpuMicroUnits)) physical CPUs and "
                    + "\(available.memory.formattedByteSize) free after pending changes; this resize needs "
                    + "\(Self.cpus(amount.cpuMicroUnits)) more physical CPUs and \(amount.memory.formattedByteSize) "
                    + "more memory under its resource class")
        }
        let key = CoordinationService.growthReservationID(
            workloadID: workloadID, generation: generation, mutationID: mutationID)
        guard !row.state.pending.contains(where: { $0.reservationID == key }) else {
            throw Abort(.conflict, reason: "Growth mutation already staged")
        }
        row.state.pending.append(
            .init(
                reservationID: key, kind: .vm, workloadID: workloadID, generation: generation,
                resourceClass: admission.snapshot, previousReservation: previous, reservation: admission.reservation,
                backend: backend, cpuMicroUnits: amount.cpuMicroUnits, memoryBytes: amount.memory))
        try await row.save(on: db)
        return (key, available)
    }

    private static func cpus(_ microUnits: Int64) -> String {
        String(format: "%.2f", Double(microUnits) / 1_000_000)
    }

    enum ReportOutcome: Sendable {
        case legacy
        case refused
        case accepted([String])
    }

    /// Persist net resources and remove only proven covered durable commitments
    /// atomically. Coordination keys are released by the caller AFTER commit.
    static func accept(
        _ report: ObservedStateReport, agentID: UUID, sessionID: UUID?, inventoryComplete: Bool,
        on db: any Database
    ) async throws -> ReportOutcome {
        try report.validateProtocol()
        var normalized = report
        try normalized.normalizeProtocolValues()
        let report = normalized
        return try await db.transaction { tx in
            let (agent, row) = try await lockedState(agentID: agentID, on: tx)
            guard UUID(uuidString: report.agentID) == agentID else { return .refused }
            if let current = try await InventorySessionFence.current(agentID: agentID, on: tx), current != sessionID {
                return .refused
            }
            guard report.hasResourceEnforcement else {
                return row.state.bootID == nil ? .legacy : .refused
            }
            let snapshot = report.resourceEnforcement
            let bootID = try UUID(protocolString: snapshot.agentBootID)
            guard snapshot.sequence >= 0 else { return .refused }
            if row.state.bootID == bootID {
                guard snapshot.sequence > row.state.sequence, row.state.requestID != report.requestID else {
                    return .refused
                }
            } else if row.state.bootID != nil, row.state.sessionID == sessionID {
                return .refused
            }
            var released: [String] = []
            var complete = snapshot.inventoryComplete && inventoryComplete && accountingConsistent(report)
            if complete, let placements = row.state.placements, !placements.isEmpty {
                if let accounting = PlacementAccounting(report) {
                    row.state.placements = try await accounting.reconcile(
                        placements, agentID: agentID, architecture: agent.cpuArchitecture, on: tx)
                } else {
                    complete = false
                }
            }
            if complete {
                let keys = try snapshot.acknowledgements.values.map {
                    "\($0.kind.protocolValue):\(try UUID(protocolString: $0.workloadID).uuidString)"
                }
                // Duplicates make the whole acknowledgement set unknown.
                if Set(keys).count == keys.count {
                    for ack in snapshot.acknowledgements.values {
                        // An acknowledgement only serves to release pending
                        // claims. Nearly always there are none, so its proof is
                        // only looked at where it would release one.
                        let covered = coveredClaims(ack, pending: row.state.pending)
                        guard !covered.isEmpty, observedMatches(ack, report: report),
                            try await matchesCommitted(ack, agent: agent, on: tx)
                        else { continue }
                        released.append(contentsOf: covered)
                        row.state.pending.removeAll { covered.contains($0.reservationID) }
                    }
                }
            }
            if snapshot.inventoryComplete, inventoryComplete {
                let departed = try await departedClaims(
                    row.state.pending, agentID: agentID, report: report, on: tx)
                released.append(contentsOf: departed)
                row.state.pending.removeAll { departed.contains($0.reservationID) }
            }
            row.state.sessionID = sessionID
            row.state.bootID = bootID
            row.state.sequence = snapshot.sequence
            row.state.requestID = report.requestID
            row.state.resources = report.resources
            row.state.inventoryComplete = complete
            try await row.save(on: tx)
            agent.updateAvailableResources(report.resources)
            try await agent.save(on: tx)
            return .accepted(released)
        }
    }

    /// Growth charges of workloads that left this host. A deleted or migrated
    /// workload can never acknowledge its growth here, so its charge ends once
    /// both sides agree that it is gone: no committed row places it on this
    /// host, and the host's complete inventory no longer contains it.
    static func departedClaims(
        _ pending: [PendingResourceCommitment], agentID: UUID, report: ObservedStateReport, on db: any Database
    ) async throws -> [String] {
        var departed: [String] = []
        for claim in pending {
            let reported: Bool
            let owner: String?
            switch claim.kind {
            case .vm:
                reported = report.vms.values.contains { UUID(uuidString: $0.vmID) == claim.workloadID }
                owner = try await VM.find(claim.workloadID, on: db)?.hypervisorId
            case .sandbox:
                reported = report.sandboxes.values.contains { UUID(uuidString: $0.sandboxID) == claim.workloadID }
                owner = try await Sandbox.find(claim.workloadID, on: db)?.hypervisorId
            default: continue
            }
            if !reported, owner.flatMap(UUID.init(uuidString:)) != agentID { departed.append(claim.reservationID) }
        }
        return departed
    }

    /// Necessary arithmetic consistency; producer generation/ownership authority
    /// still supplies the proof that each footprint was included exactly once.
    static func accountingConsistent(_ report: ObservedStateReport) -> Bool {
        guard report.hasResourceEnforcement, report.resources.hasAvailableCpuMicroUnits,
            report.resources.hasMemoryAccounting
        else { return false }
        let snapshot = report.resourceEnforcement
        let cpu = report.resources.availableCpuMicroUnits
        let memory = report.resources.memoryAccounting
        guard cpu >= 0,
            memory.physicalBytes == report.resources.totalMemory,
            memory.remainingAllocatableBytes == report.resources.availableMemory,
            memory.physicalBytes >= 0, memory.hostReservedBytes >= 0, memory.workloadEffectiveBytes >= 0,
            cpu <= WorkloadResourceClassPolicy.guaranteed.cpuMicroUnits(cpus: Int(report.resources.totalCpu)),
            report.resources.availableCpu == cpu / 1_000_000
        else { return false }
        let checked = HostMemoryAccounting(
            physicalBytes: memory.physicalBytes, hostReservedBytes: memory.hostReservedBytes,
            workloadEffectiveBytes: memory.workloadEffectiveBytes, qemuOverheadBytes: memory.qemuOverheadBytes)
        guard checked == memory else { return false }
        var acknowledgedCPU: Int64 = 0
        var acknowledgedMemory: Int64 = 0
        for ack in snapshot.acknowledgements.values {
            let (nextCPU, cpuOverflow) = acknowledgedCPU.addingReportingOverflow(ack.accountedReservation.cpuMicroUnits)
            let (nextMemory, memoryOverflow) = acknowledgedMemory.addingReportingOverflow(
                ack.accountedReservation.effectiveMemoryBytes)
            guard !cpuOverflow, !memoryOverflow else { return false }
            acknowledgedCPU = nextCPU
            acknowledgedMemory = nextMemory
        }
        return acknowledgedCPU <= WorkloadResourceClassPolicy.guaranteed.cpuMicroUnits(
            cpus: Int(report.resources.totalCpu))
            - cpu
            && acknowledgedMemory <= memory.workloadEffectiveBytes
    }

    static func observedMatches(_ ack: WorkloadEnforcementAcknowledgement, report: ObservedStateReport) -> Bool {
        guard let workloadID = UUID(uuidString: ack.workloadID) else { return false }
        switch ack.kind {
        case .vm:
            let entries = report.vms.values.filter { UUID(uuidString: $0.vmID) == workloadID }
            guard entries.count == 1, let entry = entries.first else { return false }
            return entry.observedGeneration == ack.appliedGeneration
                && (!entry.hasFailedGeneration || entry.failedGeneration != ack.appliedGeneration)
                && !entry.hasLastError
                && !entry.hasConvergencePhase && entry.status == .running
        case .sandbox:
            let entries = report.sandboxes.values.filter { UUID(uuidString: $0.sandboxID) == workloadID }
            guard entries.count == 1, let entry = entries.first else { return false }
            return entry.observedGeneration == ack.appliedGeneration
                && (!entry.hasFailedGeneration || entry.failedGeneration != ack.appliedGeneration)
                && !entry.hasLastError
                && !entry.hasConvergencePhase && entry.status == .running
        default: return false
        }
    }

    static func covers(_ newer: WorkloadAdmittedReservation, _ older: WorkloadAdmittedReservation) -> Bool {
        newer.grantedCpUs >= older.grantedCpUs && newer.guestCommitmentBytes >= older.guestCommitmentBytes
            && newer.cpuMicroUnits >= older.cpuMicroUnits && newer.discountedGuestBytes >= older.discountedGuestBytes
            && newer.backendOverheadBytes >= older.backendOverheadBytes
    }

    /// A stored monotonic ledger chain proves cumulative coverage, rather than
    /// assuming an arbitrary newer generation includes earlier commitments.
    static func coveredClaims(
        _ ack: WorkloadEnforcementAcknowledgement, pending: [PendingResourceCommitment]
    ) -> [String] {
        guard let workloadID = UUID(uuidString: ack.workloadID) else { return [] }
        let claims = pending.filter {
            $0.kind == ack.kind && $0.workloadID == workloadID && $0.backend == ack.backend
                && $0.resourceClass.siteID == ack.resourceClass.siteID
                && $0.resourceClass.classID == ack.resourceClass.classID
                && $0.generation <= ack.appliedGeneration
        }.sorted { $0.generation < $1.generation }
        guard let last = claims.last,
            last.resourceClass == ack.resourceClass,
            last.reservation == ack.accountedReservation
        else { return [] }
        // Forked/same-generation attempts and gaps do not prove a chain.
        for (prior, next) in zip(claims, claims.dropFirst()) {
            guard prior.generation < next.generation, next.previousReservation == prior.reservation,
                covers(next.reservation, prior.reservation)
            else { return [] }
        }
        guard claims.allSatisfy({ covers($0.reservation, $0.previousReservation) }) else { return [] }
        return claims.map(\.reservationID)
    }

    static func matchesCommitted(
        _ ack: WorkloadEnforcementAcknowledgement, agent: Agent, on db: any Database
    ) async throws -> Bool {
        guard ack.appliedGeneration >= 0, ack.ownershipVerified, ack.cpuQuotaUnlimited,
            ack.runtimeGuestBytes > 0, ack.resourceClass.policy.kind == .burstable,
            UUID(uuidString: ack.resourceClass.siteID) == agent.$site.id,
            agent.resourceClassEnforcement?.filter({ $0.backend == ack.backend }).count == 1,
            agent.resourceClassEnforcement?.first(where: { $0.backend == ack.backend })?.supportsBurstable == true
        else { return false }
        let snapshot: WorkloadResourceClassSnapshot?
        let ledger: WorkloadAdmittedReservation?
        let generation: Int64
        let guest: Int64
        let owner: String?
        let backend: WorkloadResourceClassBackend?
        switch ack.kind {
        case .vm:
            guard let vm = try await VM.find(try UUID(protocolString: ack.workloadID), on: db), !vm.isTerminating else {
                return false
            }
            snapshot = vm.resourceClass
            ledger = vm.admittedReservation
            generation = vm.generation
            guest = vm.memory
            owner = vm.hypervisorId
            backend = vm.hypervisorType == .qemu ? .qemuVM : nil
        case .sandbox:
            guard let sandbox = try await Sandbox.find(try UUID(protocolString: ack.workloadID), on: db),
                !sandbox.isTerminating
            else {
                return false
            }
            snapshot = sandbox.resourceClass
            ledger = sandbox.admittedReservation
            generation = sandbox.generation
            guest = sandbox.memory
            owner = sandbox.hypervisorId
            backend = .jailedFirecrackerSandbox
        default: return false
        }
        guard snapshot == ack.resourceClass, ledger == ack.accountedReservation,
            generation == ack.appliedGeneration, guest == ack.runtimeGuestBytes,
            owner.flatMap(UUID.init(uuidString:)) == agent.id, backend == ack.backend,
            let ledger, ledger.guestCommitmentBytes >= guest,
            let desired = try? ack.resourceClass.policy.runtimeLimits(
                guestBytes: guest, backendOverheadBytes: ledger.backendOverheadBytes),
            desired == ack.desiredLimits,
            let aligned = try? desired.aligned(pageSizeBytes: ack.pageSizeBytes), aligned == ack.appliedLimits
        else { return false }
        return true
    }
}
