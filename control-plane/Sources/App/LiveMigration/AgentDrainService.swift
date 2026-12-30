import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Empties a host for work that interrupts its VMs (#2133, ADR 0026): closes it to
/// new work, and moves away the running VMs that can move. What it can't move is
/// the operator's to decide about, so it never stops anything.
struct AgentDrainService {
    let app: Application

    /// Moves off one host at a time. They share its link, and a guest that is
    /// sent more slowly than it writes to its memory never arrives.
    static let parallelMoves = 2
    /// After this many failed moves, a VM stays.
    static let moveAttempts = 3
    /// How long a VM may be refused a move before it counts as staying.
    static let patience: TimeInterval = 600
    static let retryDelay: TimeInterval = 30

    // MARK: - New work

    /// Stops new work on a host. Placements that already chose it commit first,
    /// or see this and choose again.
    ///
    /// Withdrawing it puts the host back to work, which also ends a drain.
    func setCordoned(_ cordoned: Bool, agentID: UUID, on db: any Database) async throws {
        try await locked(agentID, on: db) { agent, tx in
            guard agent.cordoned != cordoned || agent.drainStatus != nil else { return }
            agent.cordoned = cordoned
            if !cordoned {
                agent.drainStatus = nil
                agent.drainRequestedByID = nil
                agent.drainStartedAt = nil
                agent.drainEndedAt = nil
                try await AgentDrainItem.query(on: tx).filter(\.$agent.$id == agentID).delete()
            }
            try await agent.save(on: tx)
        }
    }

    /// Serializes changes to one host's drain, and with them the placements there.
    private func locked<Result: Sendable>(
        _ agentID: UUID, on db: any Database,
        _ body: @escaping @Sendable (Agent, any Database) async throws -> Result
    ) async throws -> Result {
        try await db.transaction { tx in
            try await AdvisoryLock.acquireTransactionLock(.object(.agentPlacement, id: agentID), on: tx)
            guard let agent = try await Agent.find(agentID, on: tx) else {
                throw Abort(.notFound, reason: "Agent not found")
            }
            return try await body(agent, tx)
        }
    }

    // MARK: - Start and stop

    /// Starts to empty the host. Asked again, it looks at every VM anew, which is
    /// how those that stayed get another chance.
    ///
    /// - Parameter maySend: which of these VMs the caller may move.
    func start(
        agentID: UUID, requestedByID: UUID?, on db: any Database,
        maySend: ([UUID]) async throws -> Set<UUID>
    ) async throws {
        // Closed first, and on its own. No VM is placed there from here on, so
        // the list below is complete.
        try await locked(agentID, on: db) { agent, tx in
            let arriving = try await VMMigration.query(on: tx).filter(\.$targetAgentID == agentID)
                .filter(\.$status ~~ VMMigrationStatus.active).count()
            guard arriving == 0 else {
                throw Abort(
                    .conflict,
                    reason: "\(arriving) VM(s) are being moved to this host. "
                        + "Wait for the moves to finish, or cancel them, before emptying it.")
            }
            agent.cordoned = true
            try await agent.save(on: tx)
        }

        let vms = try await VM.query(on: db).filter(\.$hypervisorId == agentID.uuidString).sort(\.$id).all()
        let allowed = try await maySend(vms.compactMap(\.id))
        let refusals = try await VMMigrationService(app: app).refusals(for: vms, on: db)
        let now = try await ClusterClock.read(on: db).date
        let items = vms.compactMap { vm -> (vmID: UUID, stays: String?)? in
            guard let vmID = vm.id, !vm.isOff else { return nil }
            let refusal = allowed.contains(vmID) ? refusals[vmID] : .notAllowed
            return (vmID, refusal.flatMap { $0.cause == .vm ? $0.detail : nil })
        }

        try await locked(agentID, on: db) { agent, tx in
            guard agent.cordoned else {
                throw Abort(.conflict, reason: "Somebody has put this host back to work in the meantime.")
            }
            try await AgentDrainItem.query(on: tx).filter(\.$agent.$id == agentID).delete()
            for item in items {
                // One that was deleted since has nothing left to move.
                guard try await VM.query(on: tx).filter(\.$id == item.vmID).count() == 1 else { continue }
                try await AgentDrainItem(agentID: agentID, vmID: item.vmID, stays: item.stays, at: now).create(on: tx)
            }
            agent.drainStatus = .running
            agent.drainRequestedByID = requestedByID
            agent.drainStartedAt = now
            agent.drainEndedAt = nil
            try await agent.save(on: tx)
        }
        app.logger.notice("Emptying a host", metadata: ["strato.agent.id": .string(agentID.uuidString)])
    }

    /// Starts no more moves. The host stays closed to new work.
    func stop(agentID: UUID, on db: any Database) async throws {
        let now = try await ClusterClock.read(on: db).date
        try await locked(agentID, on: db) { agent, tx in
            guard agent.drainStatus == .running else { return }
            // After a move that is just starting, or before it is admitted.
            try await AdvisoryLock.acquireTransactionLock(.object(.agentDrain, id: agentID), on: tx)
            agent.drainStatus = .stopped
            agent.drainEndedAt = now
            try await agent.save(on: tx)
        }
    }

    // MARK: - Progress

    /// Takes every drain a step further. Replicas may do this at the same time.
    func sweep() async {
        do {
            for agent in try await Agent.query(on: app.db).filter(\.$drainStatus == .running).all() {
                try await advance(agentID: agent.requireID())
            }
        } catch {
            app.logger.error("Could not look for hosts to empty: \(error)")
        }
    }

    /// Starts the next move from a host that is being emptied right away, which
    /// the next maintenance pass would do otherwise.
    func moveEnded(from agentIDs: Set<UUID>) {
        guard !agentIDs.isEmpty else { return }
        app.backgroundTasks.spawn { [app] in
            guard let db = app.liveDB,
                let draining = try? await Agent.query(on: db).filter(\.$id ~~ Array(agentIDs))
                    .filter(\.$drainStatus == .running).all(\.$id)
            else { return }
            for agentID in draining { await advance(agentID: agentID) }
        }
    }

    func advance(agentID: UUID) async {
        do {
            try await followMoves(from: agentID)
            try await startMoves(from: agentID)
            try await finishIfDone(agentID)
        } catch {
            app.logger.error(
                "Could not go on emptying a host",
                metadata: ["strato.agent.id": .string(agentID.uuidString), "error": .string("\(error)")])
        }
    }

    /// Every VM and sandbox that is on the host, or was when its drain started.
    ///
    /// Read from what they do now rather than from the drain, which knows nothing
    /// of a VM that was stopped, or that moved after the drain had ended.
    ///
    /// - Parameter mayMove: which of the VMs the caller may move. A running drain
    ///   goes by what its own caller could.
    func workloads(
        of agent: Agent, on db: any Database, mayMove: ([UUID]) async throws -> Set<UUID>
    ) async throws -> [AgentDrainWorkload] {
        let agentID = try agent.requireID()
        let isRunning = agent.drainStatus == .running
        let items = Dictionary(
            try await AgentDrainItem.query(on: db).filter(\.$agent.$id == agentID).all().map { ($0.$vm.id, $0) },
            uniquingKeysWith: { one, _ in one })
        let vms = try await VM.query(on: db)
            .group(.or) { any in
                any.filter(\.$hypervisorId == agentID.uuidString)
                if !items.isEmpty { any.filter(\.$id ~~ Array(items.keys)) }
            }
            .sort(\.$name).sort(\.$id).all()
        let vmIDs = vms.compactMap(\.id)
        let moves = Dictionary(
            vmIDs.isEmpty
                ? []
                : try await VMMigration.query(on: db).filter(\.$sourceAgentID == agentID)
                    .filter(\.$vm.$id ~~ vmIDs).filter(\.$status ~~ VMMigrationStatus.active).all()
                    .map { ($0.$vm.id, $0) },
            uniquingKeysWith: { one, _ in one })
        let here = vms.filter { $0.hypervisorId == agentID.uuidString }
        let allowed = try await mayMove(here.compactMap(\.id))
        let refusals = try await VMMigrationService(app: app).refusals(for: here, on: db)

        var workloads = try vms.map { vm in
            let vmID = try vm.requireID()
            let item = items[vmID]
            func workload(_ outcome: AgentDrainOutcome, _ reason: String? = nil) -> AgentDrainWorkload {
                AgentDrainWorkload(
                    kind: .virtualMachine, id: vmID, name: vm.name, projectId: vm.$project.id, outcome: outcome,
                    reason: reason, migrationId: moves[vmID]?.id)
            }
            if moves[vmID] != nil { return workload(.moving) }
            guard vm.hypervisorId == agentID.uuidString else { return workload(.moved) }
            guard !vm.isOff else { return workload(.off) }
            if isRunning {
                switch item?.status {
                case .waiting, .moving: return workload(item?.reason == nil ? .moves : .waits, item?.reason)
                case .stays where item?.reason != nil: return workload(.stays, item?.reason)
                case .stays, .moved, nil:
                    return workload(
                        .stays,
                        "It was not running here when the emptying started. Empty the host again to move it.")
                }
            }
            switch allowed.contains(vmID) ? refusals[vmID] : .notAllowed {
            case nil:
                // Nothing is in its way now, but its last move may have ended badly.
                let lastWasAMove = item?.migrationID != nil && item?.waitingSince == nil
                return workload(.moves, lastWasAMove ? item?.reason : nil)
            case .some(let refusal): return workload(refusal.cause == .vm ? .stays : .waits, refusal.detail)
            }
        }
        for sandbox in try await Sandbox.query(on: db).filter(\.$hypervisorId == agentID.uuidString)
            .sort(\.$name).sort(\.$id).all()
        {
            workloads.append(
                AgentDrainWorkload(
                    kind: .sandbox, id: try sandbox.requireID(), name: sandbox.name,
                    projectId: sandbox.$project.id, outcome: sandbox.isOff ? .off : .stays,
                    reason: sandbox.isOff ? nil : "Sandboxes cannot move to another host.", migrationId: nil))
        }
        return workloads
    }

    private func items(_ status: AgentDrainItemStatus, of agentID: UUID) async throws -> [AgentDrainItem] {
        try await AgentDrainItem.query(on: app.db).filter(\.$agent.$id == agentID).filter(\.$status == status)
            .sort(\.$nextTryAt).sort(\.$id).all()
    }

    /// Saves what a step decided, unless another replica or a new start of the
    /// drain got there first.
    private func save(_ item: AgentDrainItem, was status: AgentDrainItemStatus) async throws {
        try await AgentDrainItem.query(on: app.db)
            .filter(\.$id == item.requireID()).filter(\.$status == status)
            .set(\.$status, to: item.status)
            .set(\.$migrationID, to: item.migrationID)
            .set(\.$failedMoves, to: item.failedMoves)
            .set(\.$reason, to: item.reason)
            .set(\.$waitingSince, to: item.waitingSince)
            .set(\.$nextTryAt, to: item.nextTryAt)
            .update()
    }

    private func followMoves(from agentID: UUID) async throws {
        let moving = try await items(.moving, of: agentID)
        guard !moving.isEmpty else { return }
        let migrations = try await VMMigration.query(on: app.db).filter(\.$id ~~ moving.compactMap(\.migrationID)).all()
        let now = try await ClusterClock.read(on: app.db).date
        for item in moving {
            guard let migration = migrations.first(where: { $0.id == item.migrationID }) else { continue }
            switch migration.status {
            case .running, .cancelling, .completing, .reverting:
                continue
            case .succeeded:
                item.status = .moved
                item.reason = nil
            case .cancelled:
                item.status = .stays
                item.reason = "Its move was cancelled."
            case .failed:
                item.failedMoves += 1
                item.reason = "Its last move failed: \(migration.error ?? "no reason was given.")"
                item.status = item.failedMoves < Self.moveAttempts ? .waiting : .stays
                item.nextTryAt = now.addingTimeInterval(Self.retryDelay)
            }
            try await save(item, was: .moving)
        }
    }

    private func startMoves(from agentID: UUID) async throws {
        // Somebody else may have started one, or this replica just before it stopped.
        let active = try await VMMigration.query(on: app.db).filter(\.$sourceAgentID == agentID)
            .filter(\.$status ~~ VMMigrationStatus.active).all()
        for item in try await items(.waiting, of: agentID) {
            guard let migration = active.first(where: { $0.$vm.id == item.$vm.id }) else { continue }
            item.follow(migration)
            try await save(item, was: .waiting)
        }
        var free = Self.parallelMoves - active.count
        guard free > 0 else { return }
        let now = try await ClusterClock.read(on: app.db).date
        // A few at a time, so that VMs no host has room for don't hold up the rest.
        for item in try await items(.waiting, of: agentID).filter({ $0.nextTryAt <= now }).prefix(10) {
            guard free > 0 else { return }
            // Asked before each one, because a start takes its time.
            guard let agent = try await Agent.find(agentID, on: app.db), agent.drainStatus == .running else { return }
            do {
                try await tryMove(item, from: agent, at: now)
            } catch is NoFreePlace {
                return
            }
            try await save(item, was: .waiting)
            if item.status == .moving { free -= 1 }
        }
    }

    /// Others started enough moves in the meantime, or somebody stopped the drain.
    private struct NoFreePlace: Error {}

    /// Somebody else has moved the VM away in the meantime.
    struct HasLeft: Error {}

    /// Keeps to `parallelMoves` also when replicas start moves at the same time,
    /// and to VMs that are still on the host.
    static func admitMove(of vmID: UUID, from agentID: UUID, on tx: any Database) async throws {
        guard
            try await VM.query(on: tx).filter(\.$id == vmID).filter(\.$hypervisorId == agentID.uuidString)
                .count() == 1
        else { throw HasLeft() }
        try await AdvisoryLock.acquireTransactionLock(.object(.agentDrain, id: agentID), on: tx)
        let isRunning =
            try await Agent.query(on: tx).filter(\.$id == agentID).filter(\.$drainStatus == .running)
            .count() == 1
        let active = try await VMMigration.query(on: tx).filter(\.$sourceAgentID == agentID)
            .filter(\.$status ~~ VMMigrationStatus.active).count()
        guard isRunning, active < parallelMoves else { throw NoFreePlace() }
    }

    private func tryMove(_ item: AgentDrainItem, from agent: Agent, at now: Date) async throws {
        let agentID = try agent.requireID()
        guard let vm = try await VM.find(item.$vm.id, on: app.db) else { return }
        guard vm.hypervisorId == agentID.uuidString else {
            item.status = .moved
            item.reason = nil
            return
        }
        guard !vm.isOff else {
            // Nothing interrupts it any more.
            item.status = .stays
            item.reason = nil
            return
        }
        do {
            item.follow(
                try await VMMigrationService(app: app).start(
                    vmID: item.$vm.id, targetAgentID: nil, requestedByID: agent.drainRequestedByID, on: app.db,
                    admit: { [vmID = item.$vm.id] in try await Self.admitMove(of: vmID, from: agentID, on: $0) }))
        } catch let error as NoFreePlace {
            throw error
        } catch is HasLeft {
            item.status = .moved
            item.reason = nil
        } catch {
            let refusal = error as? VMMoveRefusal
            // Somebody else, or another replica, was a moment faster.
            if refusal == .alreadyMoving,
                let migration = try await VMMigration.active(forVM: item.$vm.id, on: app.db)
            {
                item.follow(migration)
                return
            }
            item.reason =
                refusal?.detail ?? (error as? any AbortError)?.reason ?? "The move could not be started."
            if refusal == nil {
                app.logger.error(
                    "Could not start to move a VM off a host that is being emptied",
                    metadata: [
                        "strato.vm.id": .string(item.$vm.id.uuidString),
                        "strato.agent.id": .string(agentID.uuidString), "error": .string("\(error)"),
                    ])
            }
            let since = item.waitingSince ?? now
            item.waitingSince = since
            item.nextTryAt = now.addingTimeInterval(Self.retryDelay)
            if refusal?.cause == .vm || now.timeIntervalSince(since) >= Self.patience { item.status = .stays }
        }
    }

    private func finishIfDone(_ agentID: UUID) async throws {
        try await app.db.requireSQL().raw(
            """
            UPDATE agents SET drain_status = 'finished', drain_ended_at = clock_timestamp()
            WHERE id = \(bind: agentID) AND drain_status = 'running' AND NOT EXISTS (
                SELECT FROM agent_drain_items
                WHERE agent_id = \(bind: agentID) AND status IN ('waiting', 'moving'))
            """
        ).run()
    }
}

/// What becomes of a workload while its host is emptied.
enum AgentDrainOutcome: String, Codable, Sendable {
    /// It can move, and has not started to.
    case moves
    /// It can move, but not right now. A drain keeps trying for a while.
    case waits
    case moving
    case moved
    /// It runs and cannot move, so work on the host interrupts it.
    case stays
    /// It does not run, so work on the host does not interrupt it.
    case off
}

struct AgentDrainWorkload: Content {
    enum Kind: String, Codable, Sendable {
        case virtualMachine = "virtual_machine"
        case sandbox
    }

    let kind: Kind
    let id: UUID
    /// Nil, as the project is, for a caller who may not see the workload.
    var name: String?
    var projectId: UUID?
    let outcome: AgentDrainOutcome
    /// Why it stays, or what it waits for.
    var reason: String?
    let migrationId: UUID?
}

extension VM {
    /// Nothing runs that work on the host could interrupt, nor is about to.
    fileprivate var isOff: Bool { desiredStatus != .running && (status == .shutdown || status == .created) }
}

extension Sandbox {
    fileprivate var isOff: Bool {
        desiredStatus != .running && (status == .stopped || status == .suspended || status == .exited)
    }
}
