import Foundation
import Fluent
import Metrics
import SQLKit
import StratoShared
import Vapor

extension AgentMaintenanceLoop {
    // MARK: - Agent auto-update rollout (issue #434)

    /// How long an assigned agent has to verify fresh target-version health
    /// or report a blocker before the sweep treats the silence as a
    /// failed update and halts the rollout. Generous on purpose: it spans the
    /// artifact download, restart, registration, and health verification.
    static let autoUpdateHealthBudgetSeconds: TimeInterval = 600

    static let autoUpdateVerificationSeconds: TimeInterval = 60

    /// How long an agent has for its host's setup (#2134), the same as the agent
    /// allows it. Alloy alone is a download of more than 100 MB.
    static let hostSetupBudgetSeconds: TimeInterval = 1800

    /// Advances the fleet's declarative agent updates (issue #434), one agent at
    /// a time unless an administrator allows more (#2274, `AgentUpdateWindow`).
    /// Cluster-singleton via the sweep lock; all rollout state lives on the agent
    /// rows, so any replica can pick up where another stopped.
    ///
    /// Per tick, each *assigned* agent is classified — an operator's "update
    /// now" writes the same assignment (STR-145), so it is tracked, budgeted,
    /// and reported exactly like a rollout one, and an in-flight manual update
    /// takes a place in the fleet rollout for the same reason a rollout
    /// assignment does: its agent restarts too.
    /// - **converged** — fresh target-version health sustained for the verification interval.
    /// - **stale** — a *rollout* assignment whose version the deployment target
    ///   has moved past: reset, including failures, so an old halt never blocks
    ///   a new target. Manual assignments are exempt — the operator named that
    ///   version (possibly a one-off build) deliberately.
    /// - **failed** — a recorded failure (agent-reported, or silence past the
    ///   health budget, recorded here). A *rollout* failure halts the fleet
    ///   until an operator intervenes or the target changes: the next agent
    ///   would most likely hit the same bad artifact. A *manual* one does not —
    ///   one operator action on one agent must not stop every other agent's
    ///   auto-update, especially since the manual assignment's own escapes
    ///   (converge, stale reset) are exactly what a terminal failure closes off.
    ///   Cancelling the assignment is what clears it.
    /// - **parked** — blocked past the health budget (e.g. running
    ///   Firecracker VMs): the assignment stays, level-triggered, so the
    ///   agent converges whenever its blocker clears — but advancement stops
    ///   waiting on it. Parked is marked by a nil `updateAttemptedAt`.
    /// - **waiting** — within budget: the agent keeps its place in the rollout.
    ///
    /// The agent with the assignment may also change its host, as far as nobody
    /// notices that (`Agent.hostSetupPermission`). It hasn't converged before
    /// that is done, so a host that can't be set up stops the rollout too.
    ///
    /// Only when nothing is failed and a place is free does the sweep assign the
    /// next eligible *enrolled* agent (deterministic name order), after proving
    /// the release actually publishes an artifact for that agent's platform.
    func sweepAgentAutoUpdates(
        at instant: ClusterInstant,
        currentInstant: @escaping @Sendable (any Database) async throws -> ClusterInstant = {
            try await ClusterClock.read(on: $0)
        }
    ) async {
        guard !isShutDown, !app.didShutdown else { return }
        guard await app.coordination.acquireSweepLock("agent_auto_update") else {
            app.logger.debug("Skipping auto-update sweep; lock held by another control-plane instance")
            return
        }

        let db = app.db
        // Nil on a dev build with no configured target: no *rollout* can run,
        // but assignments an operator made by hand (which supply their own
        // artifact, precisely for builds a release does not serve) still need
        // their convergence bookkeeping, so classification runs regardless.
        let target = autoUpdateTarget
        let canonicalTarget = target.map(AgentVersionTarget.canonical)

        do {
            // Enrolled agents (candidates for the next assignment) plus anyone
            // already carrying one — an operator's manual update assigns the
            // same field without requiring enrollment (STR-145), and it needs
            // the same convergence bookkeeping.
            let candidates = try await Agent.query(on: db)
                .group(.or) { group in
                    group
                        .filter(\.$autoUpdate == true)
                        .filter(\.$updateDesiredVersion != nil)
                }
                .sort(\.$name)
                .all()

            var canAdvance = true
            var hasParked = false
            for candidate in candidates where candidate.updateDesiredVersion != nil {
                let id = try candidate.requireID()
                let (result, goesBack) = try await db.transaction { transaction -> (UpdateDisposition, Bool) in
                    let sql = try transaction.requireSQL()
                    try await sql.raw("SELECT id FROM agents WHERE id = \(bind: id) FOR UPDATE").run()
                    // A cancel, retry or manual assignment invalidates the
                    // snapshot even when it names the same target version.
                    guard let current = try await Agent.find(id, on: transaction),
                        let assigned = current.updateDesiredVersion,
                        assigned == candidate.updateDesiredVersion,
                        current.updateAssignmentSource == candidate.updateAssignmentSource,
                        current.updateAttemptedAt == candidate.updateAttemptedAt,
                        current.updateHealthBaseline?.assignedAt == candidate.updateHealthBaseline?.assignedAt
                    else { return (.hold, false) }
                    // Reports can commit while this sweep waits for the row.
                    // Sample after reload so their receipts cannot look future-dated.
                    let evaluationInstant = try await currentInstant(transaction)
                    let hadFailed = current.updateFailureReason != nil
                    let result = try await Self.evaluateUpdate(
                        current, assigned: assigned, canonicalTarget: canonicalTarget,
                        at: evaluationInstant, on: transaction, logger: self.app.logger)
                    return (result, !hadFailed && current.updateReview.verdict == .goBack)
                }
                // Its next poll would tell it too, only later.
                if goesBack { await app.agentService.ringDesiredStateDoorbell(agentId: id.uuidString) }
                switch result {
                case .cleared:
                    // A superseded assignment can be replaced in this tick.
                    // The assignment transaction still rechecks eligibility.
                    candidate.clearUpdateAssignment()
                case .hold: canAdvance = false
                // It is in the window that is read below.
                case .wait, .skip: break
                case .parked: hasParked = true
                }
            }

            // It may have started on its host just now. The next sweep knows, and
            // goes on without it if it hasn't.
            guard !hasParked else { return }

            // Bookkeeping is done; advancing the fleet needs a target version.
            guard canAdvance, let target else {
                try await shareHostSetupTurn(assigning: false)
                return
            }

            // Nothing failed: assign the next agents, as far as there is room.
            // Eligibility mirrors the update endpoint's checks, minus the
            // hosted-workload guard — that precondition is evaluated live on
            // the agent, which is the only side that actually knows.
            let eligibilityInstant = try await currentInstant(db)
            var window = try await AgentUpdateWindow.load(target: target, limits: autoUpdateLimits, on: db)
            var eligible = candidates.filter { agent in
                agent.autoUpdate
                    && agent.updateDesiredVersion == nil
                    && AgentVersionTarget.updateAvailable(agentVersion: agent.version, target: target)
                    && agent.isOnline(at: eligibilityInstant)
                    && agent.hostOperatingSystem != nil
                    && agent.cpuArchitecture != nil
            }
            guard var next = window.next(among: eligible) else {
                guard eligible.isEmpty, window.inFlight.isEmpty else {
                    try await shareHostSetupTurn(assigning: false)
                    return
                }
                try await assignHostSetup(
                    among: candidates, target: target, at: eligibilityInstant, currentInstant: currentInstant)
                return
            }

            var hasSharedTurn = false
            while true {
                guard
                    try await assignRollout(
                        to: next, target: target, hasSharedTurn: &hasSharedTurn, currentInstant: currentInstant)
                else { return }
                try window.start(next)
                eligible.removeAll { $0.id == next.id }
                guard let following = window.next(among: eligible) else { return }
                next = following
            }
        } catch {
            app.logger.error("Agent auto-update sweep failed: \(error)")
        }
    }

    /// Gives one agent its update.
    ///
    /// - Returns: Whether it has it now. If not, the next sweep goes on.
    private func assignRollout(
        to next: Agent, target: String, hasSharedTurn: inout Bool,
        currentInstant: @escaping @Sendable (any Database) async throws -> ClusterInstant
    ) async throws -> Bool {
        let id = try next.requireID()
        // Prove the release serves this agent's platform before assigning
        // — an unresolvable artifact would leave the agent silently
        // unconverged until the budget halted the whole rollout.
        do {
            _ = try await app.agentArtifactResolver.resolve(
                version: target,
                operatingSystem: next.hostOperatingSystem ?? .linux,
                architecture: next.cpuArchitecture ?? .arm64
            )
        } catch {
            app.logger.warning(
                "Agent auto-update artifact unresolvable; not assigning (retries next sweep)",
                metadata: [
                    "strato.agent.name": .string(next.name),
                    "targetVersion": .string(target),
                    "error": .string(String(describing: error)),
                ])
            return false
        }

        if !hasSharedTurn {
            guard try await shareHostSetupTurn(assigning: true) else { return false }
            hasSharedTurn = true
        }

        // Artifact resolution suspends while operator actions and reports
        // keep committing, and without Valkey another replica may sweep too.
        // Lock and reload before assigning: fresh time alone cannot make the
        // candidate snapshot current again.
        let limits = autoUpdateLimits
        let assigned = try await app.db.transaction { transaction -> (agent: Agent, inFlight: Int)? in
            try await AdvisoryLock.acquireTransactionLock(.singleton(.agentUpdate), on: transaction)
            let window = try await AgentUpdateWindow.load(target: target, limits: limits, on: transaction)
            let sql = try transaction.requireSQL()
            try await sql.raw("SELECT id FROM agents WHERE id = \(bind: id) FOR UPDATE").run()
            guard let current = try await Agent.find(id, on: transaction) else { return nil }
            let assignmentInstant = try await currentInstant(transaction)
            guard current.autoUpdate, current.updateDesiredVersion == nil, window.permits(current),
                current.isOnline(at: assignmentInstant),
                AgentVersionTarget.updateAvailable(agentVersion: current.version, target: target),
                current.hostOperatingSystem == next.hostOperatingSystem,
                current.cpuArchitecture == next.cpuArchitecture
            else { return nil }
            current.assignUpdate(version: target, source: .rollout, at: assignmentInstant)
            try await current.save(on: transaction)
            return (current, window.inFlight.count + 1)
        }
        guard let assigned else { return false }
        Telemetry.agentAutoUpdateAssigned()
        app.logger.notice(
            "Agent auto-update assigned",
            metadata: [
                "strato.agent.name": .string(assigned.agent.name),
                "currentVersion": .string(assigned.agent.version),
                "targetVersion": .string(target),
                "hostsUpdating": .stringConvertible(assigned.inFlight),
            ])
        // Ring now for low latency; the agent's unconditional refetch is
        // the correctness backstop.
        await app.agentService.ringDesiredStateDoorbell(agentId: id.uuidString)
        return true
    }

    /// Once every agent runs the target version, gives a host its turn that is
    /// still behind: the agent before couldn't set it up, or somebody changed it.
    private func assignHostSetup(
        among candidates: [Agent], target: String, at instant: ClusterInstant,
        currentInstant: @escaping @Sendable (any Database) async throws -> ClusterInstant
    ) async throws {
        @Sendable func isEligible(_ agent: Agent, at instant: ClusterInstant) -> Bool {
            agent.awaitsHostSetup && agent.updateDesiredVersion == nil && agent.isOnline(at: instant)
                && !AgentVersionTarget.updateAvailable(agentVersion: agent.version, target: target)
        }
        guard let next = candidates.first(where: { isEligible($0, at: instant) }), let id = next.id else {
            try await shareHostSetupTurn(assigning: false)
            return
        }
        guard try await shareHostSetupTurn(assigning: true) else { return }
        let assigned = try await app.db.transaction { transaction -> Agent? in
            let sql = try transaction.requireSQL()
            try await sql.raw("SELECT id FROM agents WHERE id = \(bind: id) FOR UPDATE").run()
            guard let current = try await Agent.find(id, on: transaction) else { return nil }
            let assignmentInstant = try await currentInstant(transaction)
            guard isEligible(current, at: assignmentInstant) else { return nil }
            current.assignHostSetup(at: assignmentInstant)
            try await current.save(on: transaction)
            return current
        }
        guard let assigned else { return }
        app.logger.notice(
            "Agent may set its host up",
            metadata: [
                "strato.agent.name": .string(assigned.name), "version": .string(assigned.version),
                "changes": .array((assigned.hostSetup?.automaticChanges ?? []).map { .string($0.id) }),
            ])
        await app.agentService.ringDesiredStateDoorbell(agentId: id.uuidString)
    }

    /// Lets one agent whose assignment was parked change its host, as long as the
    /// rollout waits for no other. Only one host changes at a time.
    ///
    /// - Parameter assigning: Whether another agent is about to get its turn.
    /// - Returns: Whether it can. An agent that has just started on its host holds
    ///   the rollout again. One that has just lost its turn may have started without
    ///   its report being here yet, so the other one waits for the next sweep.
    @discardableResult
    private func shareHostSetupTurn(assigning: Bool) async throws -> Bool {
        let assigned = try await Agent.query(on: app.db).filter(\.$updateDesiredVersion != nil).sort(\.$name).all()
        let parked = assigned.filter { $0.updateHealthBaseline?.hasHostSetupTurn != nil }
        let othersHoldRollout = assigned.contains { agent in
            agent.updateFailureReason == nil
                ? agent.updateAttemptedAt != nil && agent.updateHealthBaseline?.hasHostSetupTurn == nil
                : agent.updateAssignmentSource != .manual
        }
        let contenders = parked.filter { $0.autoUpdate && $0.updateFailureReason == nil }
        let next =
            contenders.first { $0.updateAttemptedAt != nil && $0.updateHealthBaseline?.hasHostSetupTurn == true }
            ?? contenders.first { $0.updateAttemptedAt != nil } ?? contenders.first
        // One that is at work already keeps its turn, or it would be left half done.
        let isAtWork = next?.updateAttemptedAt != nil && next?.updateHealthBaseline?.hasHostSetupTurn == true
        let free = isAtWork || (!assigning && !othersHoldRollout)
        var canAssign = !contenders.contains { $0.updateAttemptedAt != nil }
        for agent in parked {
            let mayChange = free && agent.id == next?.id
            guard agent.updateHealthBaseline?.hasHostSetupTurn != mayChange else { continue }
            let id = try agent.requireID()
            let changed = try await app.db.transaction { transaction -> Bool in
                let sql = try transaction.requireSQL()
                try await sql.raw("SELECT id FROM agents WHERE id = \(bind: id) FOR UPDATE").run()
                guard let current = try await Agent.find(id, on: transaction),
                    current.updateHealthBaseline?.assignedAt == agent.updateHealthBaseline?.assignedAt,
                    current.updateAttemptedAt == agent.updateAttemptedAt
                else { return false }
                current.updateHealthBaseline?.hasHostSetupTurn = mayChange
                try await current.save(on: transaction)
                return true
            }
            if !changed || !mayChange { canAssign = false }
            guard changed else { continue }
            await app.agentService.ringDesiredStateDoorbell(agentId: id.uuidString)
        }
        return canAssign
    }

    /// `hold` stops the rollout for this sweep, `wait` only takes a place in it.
    private enum UpdateDisposition { case cleared, wait, hold, skip, parked }

    /// Classify the locked row so every write, including parking and starting
    /// verification, uses the latest report and the same assignment.
    private static func evaluateUpdate(
        _ agent: Agent, assigned: String, canonicalTarget: String?,
        at instant: ClusterInstant, on db: any Database, logger: Logger
    ) async throws -> UpdateDisposition {
        let manual = agent.updateAssignmentSource == .manual
        if !manual, let canonicalTarget, AgentVersionTarget.canonical(assigned) != canonicalTarget {
            agent.clearUpdateAssignment()
            try await agent.save(on: db)
            return .cleared
        }

        // Manual failures hold only their own assignment. Rollout failures
        // halt the fleet until an operator intervenes.
        let failure: UpdateDisposition = manual ? .skip : .hold
        guard agent.updateFailureReason == nil else { return failure }
        let now = instant.date
        if !AgentVersionTarget.updateAvailable(agentVersion: agent.version, target: assigned) {
            if let attemptedAt = agent.updateAttemptedAt,
                let startedAt = agent.updateVerificationStartedAt, attemptedAt > startedAt
            {
                agent.updateVerificationStartedAt = nil
                try await agent.save(on: db)
            }
            let cluster = agent.updateClusterEvidence(at: instant)
            if let found = agent.updateHealthVerificationFailure(at: instant, cluster: cluster) {
                agent.recordUpdateFailure(found.reason, cause: found.cause)
                try await agent.save(on: db)
                Telemetry.agentAutoUpdateFailed(reason: "post_update_health")
                logger.error(
                    "Agent update failed post-update health verification",
                    metadata: [
                        "strato.agent.name": .string(agent.name), "reason": .string(found.reason),
                        "assignmentSource": .string(agent.updateAssignmentSource?.rawValue ?? "rollout"),
                    ])
                return failure
            }
            let awaitsHostSetup = agent.awaitsHostSetup
            if awaitsHostSetup {
                // Changes to the host can break something too, so the interval
                // starts after them.
                if agent.updateVerificationStartedAt != nil || agent.updateHealthBaseline?.isSettingUpHost != true {
                    agent.updateVerificationStartedAt = nil
                    agent.updateHealthBaseline?.isSettingUpHost = true
                    try await agent.save(on: db)
                }
            } else if agent.updateHealthBaseline?.isSettingUpHost == true {
                // Setup may have taken longer than the health budget.
                agent.updateHealthBaseline?.isSettingUpHost = nil
                agent.updateVerificationStartedAt = nil
                agent.updateAttemptedAt = now
                try await agent.save(on: db)
            }
            let attemptedAt =
                agent.updateAttemptedAt ?? agent.updateTargetRegisteredAt
                ?? agent.updateHealthBaseline?.assignedAt
            let budget = awaitsHostSetup ? hostSetupBudgetSeconds : autoUpdateHealthBudgetSeconds
            let expired = attemptedAt.map { now.timeIntervalSince($0) > budget } ?? false
            var startedVerification = false
            if !awaitsHostSetup, cluster.pending == nil, agent.hasFreshUpdateHealth(at: instant) {
                // The reports have to be in time, not this sweep, which can be late.
                if let startedAt = agent.updateVerificationStartedAt,
                    now.timeIntervalSince(startedAt) >= autoUpdateVerificationSeconds,
                    let inventoryAt = agent.updateInventoryReceivedAt,
                    let dependenciesAt = agent.dependencyObservationsReceivedAt,
                    min(inventoryAt, dependenciesAt).timeIntervalSince(startedAt) >= autoUpdateVerificationSeconds,
                    attemptedAt.map({ max(inventoryAt, dependenciesAt).timeIntervalSince($0) <= budget }) ?? true
                {
                    // An artifact that an operator chose proves nothing about the release's.
                    if agent.updateArtifactOverride == nil { agent.updateVerifiedVersion = agent.version }
                    agent.clearUpdateAssignment()
                    try await agent.save(on: db)
                    Telemetry.agentAutoUpdateConverged()
                    logger.notice(
                        "Agent update passed post-update health verification",
                        metadata: ["strato.agent.name": .string(agent.name), "version": .string(agent.version)])
                    return .cleared
                }
                if !expired, agent.updateVerificationStartedAt == nil {
                    agent.updateVerificationStartedAt = now
                    startedVerification = true
                }
            }
            if expired {
                if awaitsHostSetup {
                    agent.recordUpdateFailure(
                        "didn't set its host up within \(Int(hostSetupBudgetSeconds / 60)) minutes; run `sudo strato-agent host setup` on the host to see why, and then cancel this assignment"
                    )
                    try await agent.save(on: db)
                    Telemetry.agentAutoUpdateFailed(reason: "host_setup")
                    return failure
                }
                agent.recordUpdateFailure(
                    "no fresh target-version inventory and capability verification within \(Int(autoUpdateHealthBudgetSeconds))s; review agent health, perform any needed recovery, and explicitly cancel this assignment",
                    cause: agent.missingUpdateReportCause(at: instant))
                try await agent.save(on: db)
                Telemetry.agentAutoUpdateFailed(reason: "health_budget")
                return failure
            }
            if let probeAt = cluster.probeAt {
                agent.updateHealthBaseline?.cephProbeAt = probeAt
                agent.updateHealthBaseline?.cephProbeSequence = cluster.sequence
            }
            if startedVerification || cluster.probeAt != nil { try await agent.save(on: db) }
            return .wait
        }

        // Parked assignments keep riding syncs without blocking the fleet.
        guard let attemptedAt = agent.updateAttemptedAt else { return .skip }
        let isSettingUpHost = agent.updateHealthBaseline?.isSettingUpHost == true
        // After its host the agent still has to swap and restart.
        let budget = autoUpdateHealthBudgetSeconds + (isSettingUpHost ? hostSetupBudgetSeconds : 0)
        guard now.timeIntervalSince(attemptedAt) > budget else { return .wait }
        // An agent that changes its host goes on to restart, so it is never parked.
        if !isSettingUpHost, let blocked = agent.updateBlockedReason {
            agent.updateAttemptedAt = nil
            agent.updateHealthBaseline?.hasHostSetupTurn = false
            try await agent.save(on: db)
            Telemetry.agentAutoUpdateParked()
            logger.notice(
                "Agent auto-update parked: blocked past the health budget; rollout advances without it",
                metadata: [
                    "strato.agent.name": .string(agent.name),
                    "targetVersion": .string(assigned),
                    "blockedReason": .string(blocked),
                ])
            return .parked
        }
        agent.recordUpdateFailure(
            isSettingUpHost
                ? "started to set its host up for \(assigned) and did not re-register within \(Int(budget / 60)) minutes; review the agent's log on the host"
                : "did not re-register at \(assigned) within \(Int(budget))s of assignment",
            cause: .lostContact)
        try await agent.save(on: db)
        Telemetry.agentAutoUpdateFailed(reason: "health_budget")
        logger.error(
            manual
                ? "Agent update failed: agent went silent past the health budget"
                : "Agent auto-update failed: agent went silent past the health budget; rollout halted",
            metadata: ["strato.agent.name": .string(agent.name), "targetVersion": .string(assigned)])
        return failure
    }
}
