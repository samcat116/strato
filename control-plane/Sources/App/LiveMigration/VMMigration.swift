import Fluent
import Foundation
import StratoShared
import Vapor

/// Where a live migration stands, from the control plane's point of view
/// (STR-13, ADR 0015).
///
/// The status only moves forward: `running`, possibly `cancelling`, then one of
/// two verdicts about where the guest is, then the end.
enum VMMigrationStatus: String, Codable, CaseIterable, Sendable {
    /// Both agents are asked to carry out the move.
    case running
    /// Both are asked to stop. The guest may still arrive.
    case cancelling
    /// The guest runs on the target and the VM belongs there. The source is
    /// asked to remove what it has left.
    case completing
    /// The target has no guest and never will. The source is asked to keep it,
    /// and to resume it if it had handed it over.
    case reverting
    case succeeded
    case failed
    case cancelled

    var isActive: Bool {
        switch self {
        case .running, .cancelling, .completing, .reverting: true
        case .succeeded, .failed, .cancelled: false
        }
    }

    static let active = allCases.filter(\.isActive)
}

/// What one agent last said about its side. The storable twin of
/// `VMMigrationPhase`; the protocol file says what each one promises.
enum VMMigrationSidePhase: String, Codable, Sendable {
    case preparing
    case transferring
    case handedOver = "handed_over"
    case arrived
    case absent
    case retained
    case released

    init?(_ phase: VMMigrationPhase) {
        switch phase {
        case .preparing: self = .preparing
        case .transferring: self = .transferring
        case .handedOver: self = .handedOver
        case .arrived: self = .arrived
        case .absent: self = .absent
        case .retained: self = .retained
        case .released: self = .released
        case .unspecified, .UNRECOGNIZED: return nil
        }
    }
}

/// One attempt to move a running VM from one agent to another.
///
/// The row drives both agents through desired state and is the only record of
/// who asked. `vms.hypervisor_id` changes hands exactly once under it.
/// Safety: this mutable Fluent model stays inside one logical operation.
final class VMMigration: Model, @unchecked Sendable {
    static let schema = "vm_migrations"

    @ID(key: .id) var id: UUID?
    @Parent(key: "vm_id") var vm: VM
    /// Not foreign keys: the record outlives a host that is later removed.
    struct LocalDisk: Codable, Sendable, Equatable {
        let volumeID: UUID
        let replicaID: UUID
        let size: Int64
        let generation: Int64
    }
    @OptionalField(key: "local_disk") var localDisk: LocalDisk?
    @Field(key: "source_agent_id") var sourceAgentID: UUID
    @Field(key: "target_agent_id") var targetAgentID: UUID
    @Enum(key: "status") var status: VMMigrationStatus
    @OptionalField(key: "requested_by_id") var requestedByID: UUID?
    @OptionalEnum(key: "source_phase") var sourcePhase: VMMigrationSidePhase?
    @OptionalEnum(key: "target_phase") var targetPhase: VMMigrationSidePhase?
    /// The source has acted on the verdict, so it no longer has to be told.
    @Field(key: "source_settled") var sourceSettled: Bool
    /// The target reports every volume it took over, so ordinary reconciliation
    /// can judge the VM again without mistaking them for lost.
    @Field(key: "target_ready") var targetReady: Bool
    /// Someone asked for the cancellation, as opposed to a deadline.
    @Field(key: "cancel_requested") var cancelRequested: Bool
    @OptionalField(key: "error") var error: String?
    @OptionalField(key: "transferred_bytes") var transferredBytes: Int64?
    @OptionalField(key: "remaining_bytes") var remainingBytes: Int64?
    @OptionalField(key: "downtime_ms") var downtimeMs: Int64?
    /// When the current status stops waiting. See `expire(at:)`.
    @Field(key: "deadline") var deadline: Date
    @OptionalField(key: "finished_at") var finishedAt: Date?
    @Timestamp(key: "created_at", on: .create) var createdAt: Date?

    init() {}

    init(
        id: UUID = UUID(), vmID: UUID, sourceAgentID: UUID, targetAgentID: UUID, requestedByID: UUID?, deadline: Date
    ) {
        self.id = id
        $vm.id = vmID
        self.sourceAgentID = sourceAgentID
        self.targetAgentID = targetAgentID
        self.requestedByID = requestedByID
        self.deadline = deadline
        status = .running
        sourceSettled = false
        targetReady = false
        cancelRequested = false
    }
}

// MARK: - State machine

extension VMMigration {
    /// How long a verdict waits for both agents to act on it before the VM is
    /// free for other changes again. The source is still told afterwards.
    static let verdictBudget: TimeInterval = 300

    /// Time for the whole move: a base for setting up, and a minute for each
    /// GiB of memory, which is a fifth of what a 1 Gbit/s link carries.
    static func transferBudget(memoryBytes: Int64) -> TimeInterval {
        600 + 60 * TimeInterval(memoryBytes) / TimeInterval(1 << 30)
    }

    /// Re-evaluates the row after new facts were recorded on it. True when the
    /// VM has to change hands, in the same transaction.
    func advance(at now: Date) -> Bool {
        var moves = false
        // The guest's arrival decides, whatever was asked for in the meantime.
        if status == .running || status == .cancelling {
            switch targetPhase {
            case .arrived:
                moves = true
                error = nil
                enter(.completing, until: now.addingTimeInterval(Self.verdictBudget))
            case .absent:
                enter(.reverting, until: now.addingTimeInterval(Self.verdictBudget))
            default:
                // The source only says this of a guest that never left, and
                // offers it to no one afterwards. The target then has nothing
                // it could start, even if it cannot be asked.
                if sourcePhase == .retained {
                    enter(.reverting, until: now.addingTimeInterval(Self.verdictBudget))
                }
            }
        }
        switch status {
        case .completing:
            if sourcePhase == .released { sourceSettled = true }
            if sourceSettled, targetReady { finish(.succeeded, at: now) }
        case .reverting:
            // `released` here means that the guest itself is gone.
            if sourcePhase == .retained || sourcePhase == .released { sourceSettled = true }
            if sourceSettled, localDisk == nil || targetPhase == .absent { finish(revertedStatus, at: now) }
        case .succeeded:
            if sourcePhase == .released { sourceSettled = true }
        case .failed, .cancelled:
            if sourcePhase == .retained || sourcePhase == .released { sourceSettled = true }
        case .running, .cancelling:
            break
        }
        return moves
    }

    func requestCancel(at now: Date) {
        cancelRequested = true
        if status == .running { enter(.cancelling, until: now) }
    }

    /// Acts on a passed deadline. False when there is nothing to do: a target
    /// that does not answer leaves no safe step to take.
    func expire(at now: Date) -> Bool {
        guard deadline <= now else { return false }
        // The last physical copy and its charge cannot expire on a timer.
        if localDisk != nil, status == .reverting || status == .completing { return false }
        switch status {
        case .running:
            error = "The move did not finish in time."
            enter(.cancelling, until: now)
        case .completing:
            finish(.succeeded, at: now)
        case .reverting:
            finish(revertedStatus, at: now)
        case .cancelling, .succeeded, .failed, .cancelled:
            return false
        }
        return true
    }

    private var revertedStatus: VMMigrationStatus { cancelRequested ? .cancelled : .failed }

    private func enter(_ next: VMMigrationStatus, until deadline: Date) {
        status = next
        self.deadline = deadline
    }

    private func finish(_ final: VMMigrationStatus, at now: Date) {
        status = final
        finishedAt = now
        if final == .failed, error == nil { error = "The move did not complete; the VM stayed on its host." }
        if final != .failed { error = nil }
    }

    /// What the source is told, or nil when it is no longer told anything.
    var sourceDirective: VMMigrationDirective? {
        guard !sourceSettled || status.isActive else { return nil }
        switch status {
        case .running: return .run
        case .cancelling: return .cancel
        case .completing, .succeeded: return .releaseSource
        case .reverting, .failed, .cancelled: return .keepSource
        }
    }

    /// What the target is told. It stays listed until the end, because the
    /// source's port may still exist until then.
    var targetDirective: VMMigrationDirective? {
        switch status {
        case .running, .completing: .run
        case .cancelling, .reverting: .cancel
        case .succeeded, .failed, .cancelled: nil
        }
    }
}

// MARK: - Queries

extension VMMigration {
    /// The migration the VM is part of right now.
    static func active(forVM vmID: UUID, on db: any Database) async throws -> VMMigration? {
        try await query(on: db).filter(\.$vm.$id == vmID).filter(\.$status ~~ VMMigrationStatus.active).first()
    }

    /// Every migration the agent has to be told about.
    static func involving(agentID: UUID, on db: any Database) async throws -> [VMMigration] {
        try await involving(agentIDs: [agentID], on: db)
    }

    static func involving(agentIDs: [UUID], on db: any Database) async throws -> [VMMigration] {
        guard !agentIDs.isEmpty else { return [] }
        return try await query(on: db)
            .group(.or) { any in
                any.filter(\.$status ~~ VMMigrationStatus.active)
                any.filter(\.$sourceSettled == false)
            }
            .group(.or) { side in
                side.filter(\.$sourceAgentID ~~ agentIDs)
                side.filter(\.$targetAgentID ~~ agentIDs)
            }
            .sort(\.$id)
            .all()
    }

    /// Refuses to take away an agent that still has to say where a guest is, or
    /// that is about to clean up after one. A host that is gone for good never
    /// will, and must not be kept for that.
    static func requireNoneActive(on agent: Agent, before action: String, db: any Database) async throws {
        let agentID = try agent.requireID()
        let isOnline = agent.isOnline(at: try await ClusterClock.read(on: db))
        let count = try await involving(agentID: agentID, on: db)
            .count { $0.status.isActive || (isOnline && $0.sourceAgentID == agentID) }
        guard count == 0 else {
            throw Abort(
                .conflict,
                reason: "\(count) VM(s) are being moved to or from this agent. "
                    + "Wait for the moves to finish, or cancel them, before \(action).")
        }
    }

    /// Locks the VM and then the migration, which is the order every writer
    /// uses, and hands over both as they are committed.
    static func withLocked<Result: Sendable>(
        _ id: UUID, on db: any Database,
        _ body: @escaping @Sendable (VMMigration, VM, any Database) async throws -> Result
    ) async throws -> Result? {
        try await db.transaction { tx in
            guard let vmID = try await find(id, on: tx)?.$vm.id, let vm = try await VM.find(vmID, on: tx) else {
                return nil
            }
            try await lockVolumes(of: vmID, on: tx)
            guard try await vm.lockAndRefresh(on: tx), let migration = try await find(id, on: tx) else { return nil }
            return try await body(migration, vm, tx)
        }
    }

    /// Locks the volumes attached to a VM and returns which they are. Goes
    /// before the VM's own lock, the order in which an attachment and the
    /// removal of a VM take them. A volume can still be attached until the VM
    /// is locked too, so whoever depends on the set has to look again then.
    @discardableResult
    static func lockVolumes(of vmID: UUID, on tx: any Database) async throws -> Set<UUID> {
        var locked: Set<UUID> = []
        for volume in try await Volume.query(on: tx).filter(\.$vm.$id == vmID).sort(\.$id).all()
        where try await volume.lockAndRefresh(on: tx) {
            locked.insert(try volume.requireID())
        }
        return locked
    }
}

/// VMs and volumes whose reports mean nothing while they are between hosts.
struct VMMigrationFreeze: Sendable {
    var vmIDs: Set<UUID> = []
    /// VMs that this agent may hold without owning them.
    var expectedLeftovers: Set<UUID> = []

    static func forAgent(_ agentID: String, on db: any Database) async throws -> VMMigrationFreeze {
        guard let id = UUID(uuidString: agentID) else { return VMMigrationFreeze() }
        let migrations = try await VMMigration.involving(agentID: id, on: db)
        return VMMigrationFreeze(
            vmIDs: Set(migrations.filter(\.status.isActive).map(\.$vm.id)),
            expectedLeftovers: Set(
                migrations.filter { $0.status.isActive || $0.sourceAgentID == id }.map(\.$vm.id)))
    }

    func covers(_ vm: VM) -> Bool { vm.id.map(vmIDs.contains) ?? false }
    func covers(_ volume: Volume) -> Bool { volume.$vm.id.map(vmIDs.contains) ?? false }

    static let refusal = "The VM is being moved to another host. Wait for the move to finish, or cancel it."

    /// Refuses a change to a VM that is moving, or to a volume attached to one.
    static func requireSettled<R: ConvergingResource>(_ resource: R, on db: any Database) async throws {
        switch resource {
        case let vm as VM: try await requireSettled(vmID: vm.requireID(), on: db)
        case let volume as Volume:
            if let vmID = volume.$vm.id { try await requireSettled(vmID: vmID, on: db) }
        default: break
        }
    }

    /// Call it with the VM's row locked, which is what a start waits for.
    static func requireSettled(vmID: UUID, on db: any Database) async throws {
        guard try await VMMigration.active(forVM: vmID, on: db) == nil else {
            throw Abort(.conflict, reason: refusal)
        }
    }
}
