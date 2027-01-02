import Fluent
import Foundation
import StratoShared

/// PostgreSQL, not an expiring coordination key, owns pending placement and growth charges.
final class AgentResourceAdmission: Model, @unchecked Sendable {
    static let schema = "agent_resource_admissions"
    @ID(custom: "id", generatedBy: .user) var id: UUID?
    @Field(key: "state") var state: ResourceAdmissionState
    init() {}
    init(agentID: UUID, state: ResourceAdmissionState = .init()) {
        id = agentID
        self.state = state
    }
}

struct ResourceAdmissionState: Codable, Sendable {
    var sessionID: UUID?
    var bootID: UUID?
    var sequence: Int64 = -1
    var requestID: String?
    var resources: AgentResources?
    var inventoryComplete: Bool?
    var pending: [PendingResourceCommitment] = []

    // Absent on rows written before placement was durable.
    var placements: [PlacementCommitment]?

    var amounts: ReservationAmounts {
        let placed = (placements ?? []).reduce(ReservationAmounts.zero) { sum, claim in
            sum.addingClamped(claim.uncovered)
        }
        return pending.reduce(placed) { sum, claim in
            sum.addingClamped(.init(memory: claim.memoryBytes, disk: 0, cpuMicroUnits: claim.cpuMicroUnits))
        }
    }
}

struct PendingResourceCommitment: Codable, Sendable {
    let reservationID: String
    let kind: WorkloadKind
    let workloadID: UUID
    let generation: Int64
    let resourceClass: WorkloadResourceClassSnapshot
    let previousReservation: WorkloadAdmittedReservation
    let reservation: WorkloadAdmittedReservation
    let backend: WorkloadResourceClassBackend
    let cpuMicroUnits: Int64
    let memoryBytes: Int64
}

/// Keep the original promise while the agent's share may be provisional.
/// Recompute the remainder from scratch on each accepted snapshot so a
/// failed create losing its provisional claim restores the entire charge.
struct PlacementCommitment: Codable, Sendable {
    let kind: WorkloadKind
    let workloadID: UUID
    let generation: Int64
    let bootVolumeID: UUID?
    var migrationID: UUID?
    var promised: ReservationAmounts
    var uncovered: ReservationAmounts

    init(
        kind: WorkloadKind, workloadID: UUID, generation: Int64, bootVolumeID: UUID? = nil, amount: ReservationAmounts
    ) {
        self.kind = kind
        self.workloadID = workloadID
        self.generation = generation
        self.bootVolumeID = bootVolumeID
        promised = amount
        uncovered = amount
    }
}

extension ReservationAmounts {
    func addingClamped(_ other: Self) -> Self {
        func add(_ lhs: Int64, _ rhs: Int64) -> Int64 {
            let (sum, overflow) = lhs.addingReportingOverflow(rhs)
            return overflow ? .max : sum
        }
        return .init(
            memory: add(memory, other.memory), disk: add(disk, other.disk),
            cpuMicroUnits: add(cpuMicroUnits, other.cpuMicroUnits))
    }
}
