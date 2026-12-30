import Fluent
import Foundation
import Vapor

/// Whether a host is being emptied (#2133). No status means that nobody asked
/// for it since the host last took new work.
enum AgentDrainStatus: String, Codable, CaseIterable, Sendable {
    /// VMs are being moved away.
    case running
    /// An operator stopped it. Moves that had started still finish.
    case stopped
    /// Every VM has moved, or is known to stay.
    case finished
}

/// What a drain does next with one VM. What an operator sees of it is derived
/// from the VM and its moves instead, which go on after the drain has ended.
enum AgentDrainItemStatus: String, Codable, Sendable {
    case waiting
    case moving
    case moved
    case stays
}

/// One VM that was on a host when its drain started.
/// Safety: this mutable Fluent model stays inside one logical operation.
final class AgentDrainItem: Model, @unchecked Sendable {
    static let schema = "agent_drain_items"

    @ID(key: .id) var id: UUID?
    @Parent(key: "agent_id") var agent: Agent
    @Parent(key: "vm_id") var vm: VM
    @Enum(key: "status") var status: AgentDrainItemStatus
    /// The last move that was started for it.
    @OptionalField(key: "migration_id") var migrationID: UUID?
    @Field(key: "failed_moves") var failedMoves: Int
    /// Why it stays, or what it waits for. Worded as a sentence.
    @OptionalField(key: "reason") var reason: String?
    /// Since when every attempt to start a move was refused.
    @OptionalField(key: "waiting_since") var waitingSince: Date?
    @Field(key: "next_try_at") var nextTryAt: Date

    init() {}

    init(agentID: UUID, vmID: UUID, stays reason: String?, at now: Date) {
        id = UUID()
        $agent.id = agentID
        $vm.id = vmID
        status = reason == nil ? .waiting : .stays
        self.reason = reason
        failedMoves = 0
        nextTryAt = now
    }
}

extension AgentDrainItem {
    func follow(_ migration: VMMigration) {
        status = .moving
        migrationID = migration.id
        reason = nil
        waitingSince = nil
    }
}
