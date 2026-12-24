import Fluent
import SQLKit
import StratoShared
import Vapor

extension WorkloadResourceClassPolicy: Content {}
extension WorkloadResourceClassSnapshot: Content {}
extension WorkloadResourceClassReference: Content {}

/// Catalog edits never touch admitted workload rows or generations.
enum WorkloadResourceClassService {
    struct Admission: Sendable {
        let snapshot: WorkloadResourceClassSnapshot
        let reservation: WorkloadAdmittedReservation

        func additionalReservation(over previous: WorkloadAdmittedReservation) -> ReservationAmounts {
            ReservationAmounts(
                memory: max(0, reservation.effectiveMemoryBytes - previous.effectiveMemoryBytes), disk: 0,
                cpuMicroUnits: max(0, reservation.cpuMicroUnits - previous.cpuMicroUnits))
        }
    }

    /// Caller holds the workload row lock inside the placement/mutation transaction.
    /// The shared site lock orders this admission before or after a catalog edit.
    static func currentPolicy(_ snapshot: WorkloadResourceClassSnapshot, on db: any Database) async throws
        -> WorkloadResourceClassSnapshot
    {
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        let siteID = try UUID(protocolString: snapshot.siteID)
        try await sql.raw("SELECT id FROM sites WHERE id = \(bind: siteID) FOR SHARE").run()
        guard let site = try await Site.find(siteID, on: db),
            let current = try site.resourceClasses().first(where: { $0.classID == snapshot.classID }),
            current.policy.kind == snapshot.policy.kind
        else { throw Abort(.conflict, reason: "The admitted resource class no longer exists in its site") }
        return current
    }

    /// Transaction planning only: this does not grant runtime admission or bypass its gates.
    static func placement(
        _ snapshot: WorkloadResourceClassSnapshot?, cpus: Int, memory: WorkloadMemoryReservation, on db: any Database
    ) async throws -> Admission? {
        guard let snapshot else { return nil }
        let current = try await currentPolicy(snapshot, on: db)
        return Admission(snapshot: current, reservation: .init(cpus: cpus, memory: memory, policy: current.policy))
    }

    /// Preserve historical pricing and resolve the catalog only for positive growth.
    static func growth(
        _ snapshot: WorkloadResourceClassSnapshot?, admitted: WorkloadAdmittedReservation?, currentCPUs: Int,
        currentMemory: WorkloadMemoryReservation, cpus: Int, memory: WorkloadMemoryReservation, on db: any Database
    ) async throws -> Admission? {
        guard let snapshot else { return nil }
        if snapshot.policy.kind == .guaranteed {
            guard admitted != nil else { return nil }
            return Admission(snapshot: snapshot, reservation: .init(cpus: cpus, memory: memory, policy: .guaranteed))
        }
        guard cpus > currentCPUs || memory.guestBytes > currentMemory.guestBytes else { return nil }
        guard let admitted else {
            throw Abort(
                .conflict,
                reason:
                    "Burstable growth requires its persisted admitted commitment; historical pricing cannot be inferred"
            )
        }
        let current = try await currentPolicy(snapshot, on: db)
        return Admission(
            snapshot: current, reservation: admitted.growing(cpus: cpus, memory: memory, policy: current.policy))
    }

    struct GrowthClaim: Sendable {
        let agentID: String
        let reservationID: String
        let generation: Int64
    }

    /// A commit whose outcome cannot be proven failed keeps its claim until
    /// acknowledgement/TTL; rollback cleanup never deletes another mutation's claim.
    static func releaseRolledBackGrowth(
        _ claim: GrowthClaim?, vmID: UUID, coordination: CoordinationService, on db: any Database
    ) async {
        guard let claim else { return }
        do {
            let committed = try await VM.find(vmID, on: db)
            if let committed, committed.generation >= claim.generation { return }
            await coordination.releaseReservation(agentId: claim.agentID, vmId: claim.reservationID)
        } catch { /* Ambiguous commit: retain the conservative reservation. */  }
    }

    static func prepareVMResize(
        _ vm: VM, cpu: Int, memory: Int64, mutationID: UUID, coordination: CoordinationService, on db: any Database
    ) async throws -> GrowthClaim? {
        guard vm.resourceClass != nil, let agentID = vm.hypervisorId.flatMap(UUID.init(uuidString:)),
            let agent = try await Agent.find(agentID, on: db),
            let committed = try await VM.find(vm.id, on: db)
        else { return nil }
        if committed.resourceClass?.policy.kind == .burstable, cpu <= committed.cpu, memory <= committed.memory {
            return nil
        }
        guard vm.resourceClass?.policy.kind != .burstable || vm.hypervisorType != .qemu || agent.cpuArchitecture != nil
        else {
            throw Abort(
                .conflict, reason: "The placed agent has not reported the architecture required for class accounting")
        }
        func footprint(_ bytes: Int64, maximum: Int64) -> WorkloadMemoryReservation {
            .vm(
                memoryBytes: bytes, maxMemoryBytes: maximum, hypervisorType: vm.hypervisorType,
                architecture: agent.cpuArchitecture ?? .current,
                qemuOverheadBytes: agent.memoryAccounting?.qemuOverheadBytes
                    ?? WorkloadMemoryReservation.defaultQEMUOverheadBytes)
        }
        if let snapshot = committed.resourceClass, snapshot.policy.kind == .burstable {
            let current = try await currentPolicy(snapshot, on: db)
            try await requireHostReadiness(
                current, backend: vm.hypervisorType.resourceClassBackend, agentID: try agent.requireID().uuidString,
                on: db)
        }
        if let admission = try await growth(
            committed.resourceClass, admitted: committed.admittedReservation,
            currentCPUs: committed.cpu, currentMemory: footprint(committed.memory, maximum: committed.maxMemory),
            cpus: cpu, memory: footprint(memory, maximum: max(committed.maxMemory, memory)), on: db)
        {
            var claim: GrowthClaim?
            if admission.snapshot.policy.kind == .burstable, let previous = committed.admittedReservation {
                let additional = admission.additionalReservation(over: previous)
                if additional.cpuMicroUnits > 0 || additional.memory > 0 {
                    guard committed.generation < Int64.max else {
                        throw Abort(.conflict, reason: "Workload generation exhausted")
                    }
                    let generation = committed.generation + 1
                    let agentID = try agent.requireID().uuidString
                    let (reservationID, capacity) = try await ResourceAdmissionService.stageGrowth(
                        agentID: try agent.requireID(), workloadID: try committed.requireID(),
                        generation: generation, mutationID: mutationID, admission: admission,
                        previous: previous, backend: .qemuVM, on: db)
                    guard
                        await coordination.reserveGrowthCapacity(
                            agentId: agentID, workloadID: try committed.requireID(),
                            generation: generation, mutationID: mutationID, amounts: additional, capacity: capacity)
                    else {
                        throw Abort(
                            .conflict,
                            reason: "Additional class commitment does not fit the host after in-flight claims")
                    }
                    claim = GrowthClaim(
                        agentID: agentID,
                        reservationID: reservationID,
                        generation: generation)
                }
            }
            vm.resourceClass = admission.snapshot
            vm.admittedReservation = admission.reservation
            return claim
        }
        return nil
    }

    /// Host readiness is necessary evidence, not proof of a workload's applied limits.
    /// The runtime separately guards pre-execution enforcement/readback by generation.
    static func hostRefusal(
        _ snapshot: WorkloadResourceClassSnapshot, backend: WorkloadResourceClassBackend, agent: Agent, now: Date
    ) -> String? {
        guard snapshot.policy.kind == .burstable else { return nil }
        guard agent.$site.id == UUID(uuidString: snapshot.siteID) else {
            return "Resource class does not belong to the selected agent's site"
        }
        return BurstableHostEvidence(agent: agent, evaluatedAt: now).refusal(of: snapshot.policy, backend: backend)
    }

    static func requireHostReadiness(
        _ snapshot: WorkloadResourceClassSnapshot?, backend: WorkloadResourceClassBackend?, agentID: String,
        on db: any Database
    ) async throws {
        guard let snapshot, snapshot.policy.kind == .burstable else { return }
        guard let backend else {
            throw unenforceableBackend
        }
        guard let id = UUID(uuidString: agentID), let agent = try await Agent.find(id, on: db), agent.status == .online
        else {
            throw Abort(.conflict, reason: "The selected class host is no longer online")
        }
        let now = try await ClusterClock.read(on: db)
        if let refusal = hostRefusal(snapshot, backend: backend, agent: agent, now: now.date) {
            throw Abort(
                .unprocessableEntity,
                reason: "Host \(agent.name) cannot take burstable work: \(refusal)")
        }
    }

    /// Refuses a class at the API that no host could ever enforce for this hypervisor.
    static func requireEnforceable(
        _ snapshot: WorkloadResourceClassSnapshot?, hypervisorType: HypervisorType
    ) throws {
        guard snapshot?.policy.kind == .burstable, hypervisorType.resourceClassBackend == nil else { return }
        throw unenforceableBackend
    }

    private static let unenforceableBackend = Abort(
        .unprocessableEntity,
        reason: "The burstable class needs a QEMU VM or a sandbox; this hypervisor cannot enforce its limits")

    static func resolve(
        _ reference: WorkloadResourceClassReference?, project: Project, req: Request
    ) async throws -> WorkloadResourceClassSnapshot? {
        guard let reference else { return nil }
        guard let site = try await Site.find(reference.siteID, on: req.db),
            try await req.can("site:read", on: IAMNode(type: .site, id: reference.siteID))
        else { throw Abort(.notFound, reason: "Resource class site not found") }
        let projectScope = try OrganizationScope.from(
            organizationID: project.$organization.id, organizationalUnitID: project.$organizationalUnit.id)
        guard let projectRoot = try await projectScope?.rootOrganizationID(on: req.db),
            try await site.rootOrganizationID(on: req.db) == projectRoot
        else { throw Abort(.notFound, reason: "Resource class site not found") }
        guard
            let snapshot = try site.resourceClasses().first(where: { UUID(uuidString: $0.classID) == reference.classID }
            )
        else {
            throw Abort(.notFound, reason: "Resource class not found")
        }
        return snapshot
    }
}

extension HypervisorType {
    /// The backend that enforces resource classes for this kind of VM. Ordinary
    /// Firecracker VMs run without a jailer and Apple VMs without cgroups, so
    /// neither has one. Sandboxes always use `jailedFirecrackerSandbox`.
    var resourceClassBackend: WorkloadResourceClassBackend? { self == .qemu ? .qemuVM : nil }
}

/// What a host last reported about its ability to take burstable work.
struct BurstableHostEvidence: Sendable {
    let enforcement: [WorkloadResourceClassEnforcement]
    let telemetry: HostResourceTelemetry?
    let telemetryReceivedAt: Date?
    /// Cluster time at which the evidence is judged; never earlier than the read.
    let evaluatedAt: Date

    init(agent: Agent, evaluatedAt: Date) {
        enforcement = agent.resourceClassEnforcement ?? []
        telemetry = agent.resourceTelemetry
        telemetryReceivedAt = agent.resourceTelemetryReceivedAt
        self.evaluatedAt = evaluatedAt
    }

    /// Why this host takes no new burstable work right now; nil when it does.
    func refusal(of policy: WorkloadResourceClassPolicy, backend: WorkloadResourceClassBackend) -> String? {
        guard Self.supports(backend, enforcement: enforcement) else {
            return "its agent has not confirmed that it can enforce burstable limits"
        }
        guard let telemetryReceivedAt else { return "it has not reported its CPU and memory pressure yet" }
        return policy.admissionRefusal(telemetry: telemetry, now: evaluatedAt, receivedAt: telemetryReceivedAt)
    }

    /// Exactly one complete record: a duplicate makes the evidence ambiguous.
    static func supports(
        _ backend: WorkloadResourceClassBackend, enforcement: [WorkloadResourceClassEnforcement]
    ) -> Bool {
        let records = enforcement.filter { $0.backend == backend }
        return records.count == 1 && records[0].supportsBurstable
    }
}
