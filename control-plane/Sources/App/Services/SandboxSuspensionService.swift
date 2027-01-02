import Fluent
import StratoShared
import Vapor

/// Runs inside the sandbox row-lock transaction. Quota admission uses the
/// existing shared quota locks; row state is the canonical reservation ledger.
enum SandboxSuspensionService {
    static func admitSuspension(_ sandbox: Sandbox, on db: any Database) async throws {
        guard sandbox.hypervisorId != nil, sandbox.observedGeneration > 0,
            let estimate = sandbox.suspensionStorageEstimateBytes, estimate > 0
        else { throw Abort(.conflict, reason: "Agent has not reported a durable suspension storage estimate") }
        let (budget, overflow) = sandbox.suspensionStorageBytes.addingReportingOverflow(estimate)
        guard !overflow else { throw Abort(.conflict, reason: "Checkpoint storage estimate overflow") }
        let project = try await sandbox.project(on: db)
        try await QuotaEnforcementService.reserveSnapshotStorage(
            for: project, environment: sandbox.environment, size: estimate, on: db)
        sandbox.suspensionStorageBytes = budget
    }

    /// The default stop's admission: suspend when the agent has reported a
    /// checkpoint estimate, its host has room to verify the checkpoint, and the
    /// project's storage quota can hold it. Otherwise report `false` so the
    /// caller pauses instead. Only those refusals fall back; any other error
    /// still fails the stop.
    static func admitSuspensionIfPossible(_ sandbox: Sandbox, on db: any Database) async throws -> Bool {
        guard sandbox.hypervisorId != nil, sandbox.observedGeneration > 0,
            let estimate = sandbox.suspensionStorageEstimateBytes, estimate > 0
        else { return false }
        guard try await hostCanVerifyCheckpoint(of: sandbox, estimate: estimate, on: db) else { return false }
        do {
            try await admitSuspension(sandbox, on: db)
            return true
        } catch let abort as Abort where abort.status == .forbidden {
            // Quota refusal. Its check runs before any reservation is applied,
            // so nothing is left half-reserved in the enclosing transaction.
            return false
        }
    }

    /// Whether a suspension was admitted and its checkpoint is still to be
    /// taken. The guest runs until then, or is paused when the suspension
    /// follows a snapshot that stopped it.
    private static func awaitsCapture(_ sandbox: Sandbox, observed: ObservedSandboxState) -> Bool {
        sandbox.desiredStatus == .suspended && sandbox.suspensionComputeReserved
            && sandbox.suspensionStorageBytes > 0 && [.running, .stopped].contains(observed.status)
    }

    /// Sets aside more storage for a pending suspension whose guest wrote more
    /// than was admitted. The agent waits until the budget suffices. While it
    /// waits, the estimate is the admitted one and so never goes down, or the
    /// same growth would be charged twice. A quota without room leaves both as
    /// they are, and the suspension runs into its deadline.
    private static func admitGrowth(
        of sandbox: Sandbox, from admitted: Int64, to estimate: Int64, on db: any Database
    ) async throws -> Bool {
        guard estimate > admitted else { return false }
        let growth = estimate - admitted
        let (budget, overflow) = sandbox.suspensionStorageBytes.addingReportingOverflow(growth)
        guard !overflow else { return false }
        let project = try await sandbox.project(on: db)
        do {
            try await QuotaEnforcementService.reserveSnapshotStorage(
                for: project, environment: sandbox.environment, size: growth, on: db)
        } catch let abort as Abort where abort.status == .forbidden {
            return false
        }
        sandbox.suspensionStorageBytes = budget
        sandbox.suspensionStorageEstimateBytes = estimate
        return true
    }

    /// Mirrors what the agent claims before it suspends: the allowance of the
    /// VMM that verifies the checkpoint, and two copies of the checkpoint on
    /// disk. The agent decides for itself again, and this uses its last report,
    /// so a host that fills up in between can still refuse.
    private static func hostCanVerifyCheckpoint(
        of sandbox: Sandbox, estimate: Int64, on db: any Database
    ) async throws -> Bool {
        guard let hypervisorId = sandbox.hypervisorId, let agentID = UUID(uuidString: hypervisorId),
            let agent = try await Agent.find(agentID, on: db)
        else { return true }
        return agent.availableMemory >= WorkloadMemoryReservation.firecrackerOverheadBytes
            && agent.availableDisk / 2 >= estimate
    }

    static func admitWake(_ sandbox: Sandbox, on db: any Database) async throws {
        sandbox.suspensionAfterSnapshotId = nil
        guard !sandbox.suspensionComputeReserved else { return }
        let project = try await sandbox.project(on: db)
        try await QuotaEnforcementService.reserveVMResize(
            for: project, environment: sandbox.environment,
            vcpuDelta: sandbox.cpus, memoryDelta: sandbox.memory, on: db)
        sandbox.suspensionComputeReserved = true
    }

    static func apply(_ observed: ObservedSandboxState, to sandbox: Sandbox, on db: any Database) async throws -> Bool {
        try observed.validateProtocol()
        var normalized = observed
        try normalized.normalizeProtocolValues()
        let observed = normalized
        var changed = false
        let refusedCurrentGeneration =
            !observed.hasConvergencePhase && observed.hasFailedGeneration
            && observed.failedGeneration == sandbox.generation
        if observed.optionalSuspensionStorageEstimateBytes == 0, sandbox.suspensionStorageEstimateBytes != nil,
            refusedCurrentGeneration || !awaitsCapture(sandbox, observed: observed)
        {
            // The host lacks the Firecracker that could load a checkpoint. The
            // next stop pauses instead. A pending suspension keeps its estimate,
            // from which its growth is counted once that Firecracker is back,
            // until the host refuses it: its storage is then given back below,
            // and what an earlier checkpoint holds doesn't make it pending.
            sandbox.suspensionStorageEstimateBytes = nil
            changed = true
        }
        if let estimate = observed.optionalSuspensionStorageEstimateBytes,
            estimate > 0,
            estimate != sandbox.suspensionStorageEstimateBytes
        {
            if awaitsCapture(sandbox, observed: observed), let admitted = sandbox.suspensionStorageEstimateBytes {
                changed = try await admitGrowth(of: sandbox, from: admitted, to: estimate, on: db)
            } else {
                sandbox.suspensionStorageEstimateBytes = estimate
                changed = true
            }
        }
        if refusedCurrentGeneration, observed.status == .running,
            let retained = observed.optionalSuspensionStorageReservedBytes,
            retained >= 0, retained < sandbox.suspensionStorageBytes
        {
            sandbox.suspensionStorageBytes = retained
            try await sandbox.save(on: db)
            try await QuotaEnforcementService.refreshSandboxReservations(sandbox, on: db)
            changed = true
        }
        guard observed.observedGeneration == sandbox.generation,
            !observed.hasConvergencePhase,
            (!observed.hasFailedGeneration || observed.failedGeneration != sandbox.generation),
            let evidence = observed.optionalSuspension, evidence.verified,
            evidence.storageBytes > 0
        else { return changed }
        let release = evidence.permitsComputeRelease(
            for: observed, desiredGeneration: sandbox.generation,
            desiredStatus: sandbox.desiredStatus, admittedBytes: sandbox.suspensionStorageBytes)
        // Retained checkpoints continue consuming storage after wake. Unknown
        // reports never erase either a reservation or the recovery reference.
        guard release || (sandbox.suspensionComputeReserved && observed.status == .running) else { return changed }
        let quotaChanged =
            sandbox.suspensionComputeReserved == release
            || sandbox.suspensionStorageBytes != evidence.storageBytes
        if sandbox.suspensionEvidence != evidence || quotaChanged {
            sandbox.suspensionEvidence = evidence
            sandbox.suspensionStorageBytes = evidence.storageBytes
            sandbox.suspensionComputeReserved = !release
            changed = true
            // Publish ledger facts before the recount in this same transaction.
            try await sandbox.save(on: db)
            try await QuotaEnforcementService.refreshSandboxReservations(sandbox, on: db)
        }
        return changed
    }
}
