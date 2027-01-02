import Foundation
import Vapor
import StratoShared
import NIOWebSocket
import Fluent
import NIOCore
import NIOConcurrencyHelpers
import SQLKit
import Tracing
import Metrics

/// Owns serialized observed-state report ingestion and durable status projection.
extension AgentService {
    // MARK: - Observed-state reports (issue #260)

    /// Serialize observed-state report application per agent. `applyObserved-
    /// StateReport` suspends repeatedly (coordination store, per-VM database
    /// writes), so applying each report in an independent task would let actor
    /// reentrancy interleave two reports from the same agent — and a stale
    /// report finishing last could flip `vm.status` backwards and fire
    /// spurious drift telemetry. Chaining on the previous report preserves the
    /// agent's own send order.
    @discardableResult
    func enqueueObservedStateReport(_ envelope: MessageEnvelope, fromAgentKey agentKey: String) -> Task<Void, Never> {
        enqueueObservedStateReport(
            envelope, fromAgentKey: agentKey, inventorySession: observedInventorySessions[agentKey])
    }

    /// Network frames retain their socket's token even if enqueue is delayed
    /// beyond a successor registration. Both actor and SQL ownership are checked.
    @discardableResult
    func enqueueObservedStateReport(
        _ envelope: MessageEnvelope, fromAgentKey agentKey: String, inventorySession session: UUID?
    ) -> Task<Void, Never> {
        if let task = acceptObservedStateReport(
            envelope, bytes: 0, fromAgentKey: agentKey, inventorySession: session)
        {
            return task
        }
        app.logger.error("Refused an observed-state report", metadata: ["strato.agent.identity": .string(agentKey)])
        return Task {}
    }

    /// Takes a report into the agent's lane, or into the place of one that still
    /// waits there; see `WaitingReports`. Nil when there is no room for it: the
    /// caller then has to close the connection, and the agent reports everything
    /// again when it is back.
    ///
    /// `bytes` is the size of the frame that brought the report.
    func acceptObservedStateReport(
        _ envelope: MessageEnvelope, bytes: Int, fromAgentKey agentKey: String, inventorySession session: UUID?
    ) -> Task<Void, Never>? {
        let tail = reportTails[agentKey]
        switch waitingReports[agentKey, default: WaitingReports()].placement(
            of: envelope, session: session, bytes: bytes, tail: tail?.id, replicaBytes: waitingReportBytes)
        {
        case .refused:
            Telemetry.observedReportOverload(action: "refused")
            return nil
        case .merged(let lane):
            Telemetry.observedReportOverload(action: "merged")
            waitingReports[agentKey]?.replace(at: lane, with: envelope, bytes: bytes)
            recordWaitingReports()
            return tail?.task
        case .last:
            let task = enqueueInventoryOperation(for: agentKey) { [weak self] lane in
                await withBackgroundSpan("agent observed state") {
                    await self?.applyWaitingReport(at: lane, fromAgentKey: agentKey)
                }
            }
            waitingReports[agentKey, default: WaitingReports()].append(
                .init(lane: nextReportTailId, envelope: envelope, session: session, bytes: bytes, since: .now))
            recordWaitingReports()
            return task
        }
    }

    /// A report stops waiting when its turn comes, also if it isn't applied.
    private func applyWaitingReport(at lane: UInt64, fromAgentKey agentKey: String) async {
        let report = waitingReports[agentKey]?.take(lane)
        if waitingReports[agentKey]?.reports.isEmpty == true { waitingReports.removeValue(forKey: agentKey) }
        recordWaitingReports()
        guard let report, !Task.isCancelled else { return }
        await applyQueuedObservedStateReport(
            report.envelope, fromAgentKey: agentKey, inventorySession: report.session)
    }

    private var waitingReportBytes: Int { waitingReports.values.reduce(0) { $0 + $1.bytes } }

    private func recordWaitingReports() {
        Telemetry.recordWaitingReports(
            count: waitingReports.values.reduce(0) { $0 + $1.reports.count }, bytes: waitingReportBytes,
            oldestAge: waitingReports.values.compactMap(\.reports.first?.since).min()
                .map { ContinuousClock.now - $0 } ?? .zero)
    }

    /// Session transitions share this lane with the entire asynchronous apply,
    /// including its destructive transactions. A successor drains its predecessor
    /// before resetting the baseline; actor reentrancy cannot cross that boundary.
    ///
    /// Tracked, so that shutdown waits for it and can cancel it: every operation
    /// uses the database.
    @discardableResult
    func enqueueInventoryOperation(
        for agentKey: String, operation: @escaping @Sendable (_ lane: UInt64) async -> Void
    ) -> Task<Void, Never> {
        nextReportTailId &+= 1
        let id = nextReportTailId
        let predecessor = reportTails[agentKey]?.task
        let task = backgroundTasks.spawn { [weak self] in
            await predecessor?.value
            await operation(id)
            await self?.retireReportTail(agentKey: agentKey, id: id)
        }
        reportTails[agentKey] = (id, task)
        return task
    }

    /// Runs `operation` in the agent's inventory lane and returns its result.
    /// Throws `CancellationError` without running it when shutdown has cancelled
    /// the caller or the lane.
    func inInventoryOrder<Value: Sendable>(
        for agentKey: String, operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            enqueueInventoryOperation(for: agentKey) { _ in
                do {
                    try Task.checkCancellation()
                    continuation.resume(returning: try await operation())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Drop the chain bookkeeping once the finishing link is still the tail,
    /// so idle agents don't pin their last report task forever.
    func retireReportTail(agentKey: String, id: UInt64) {
        if reportTails[agentKey]?.id == id {
            reportTails.removeValue(forKey: agentKey)
        }
    }

    struct InventoryPool {
        var active = 0
        var waiters = CircularBuffer<(id: UUID, continuation: CheckedContinuation<Bool, Never>)>()
    }

    private func tryAcquireInventorySlot(for pool: ObjectIdentifier) -> Bool {
        guard inventoryPools[pool, default: InventoryPool()].active < inventorySlotsPerLoop else { return false }
        inventoryPools[pool, default: InventoryPool()].active += 1
        return true
    }

    /// Fluent pools are per event loop. Admit only the head of each agent's
    /// ordered lane and leave at least half of each pool for other work.
    /// No waiter holds a session. Cancellation passes the slot straight on.
    private func acquireInventorySlot(for pool: ObjectIdentifier) async -> Bool {
        if tryAcquireInventorySlot(for: pool) { return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                inventoryPools[pool, default: InventoryPool()].waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelInventoryWaiter(id, in: pool) }
        }
    }

    private func cancelInventoryWaiter(_ id: UUID, in pool: ObjectIdentifier) {
        // If release already won, the resumed caller owns the slot and its
        // defer passes it on. Otherwise no holder needs to finish for shutdown.
        guard let index = inventoryPools[pool]?.waiters.firstIndex(where: { $0.id == id }) else { return }
        inventoryPools[pool]?.waiters.remove(at: index).continuation.resume(returning: false)
    }

    private func releaseInventorySlot(for pool: ObjectIdentifier) {
        if let next = inventoryPools[pool]?.waiters.popFirst() {
            next.continuation.resume(returning: true)
        } else {
            inventoryPools[pool]?.active -= 1
        }
    }

    /// Offline DELETE has no report lane. Charge its background reap to
    /// the same pool before opening the outer transaction.
    func withFinalizerSlot<Value: Sendable>(
        on db: any Database, operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        let pool = ObjectIdentifier(db.eventLoop)
        guard await acquireInventorySlot(for: pool) else { throw CancellationError() }
        defer { releaseInventorySlot(for: pool) }
        try Task.checkCancellation()
        return try await operation()
    }

    /// For a sweep, which comes back on its own and must not hold up the
    /// maintenance tick behind queued reports. Nil when no slot is free.
    func withFreeFinalizerSlot<Value: Sendable>(
        on db: any Database, operation: @Sendable () async throws -> Value
    ) async throws -> Value? {
        let pool = ObjectIdentifier(db.eventLoop)
        guard tryAcquireInventorySlot(for: pool) else { return nil }
        defer { releaseInventorySlot(for: pool) }
        try Task.checkCancellation()
        return try await operation()
    }

    /// Handle an agent's full observed-state report: verify the authenticated
    /// connection owns the claimed agent, refresh the agent row's resources and
    /// liveness (mirroring the heartbeat path), then hand the workload contents
    /// to `ObservedStateApplier`.
    ///
    /// `agentKey` identifies the authenticated connection, mirroring the
    /// heartbeat's ownership check. Callers outside tests should go through
    /// `enqueueObservedStateReport` so same-agent reports apply in order.
    func applyObservedStateReport(_ envelope: MessageEnvelope, fromAgentKey agentKey: String) async {
        await enqueueObservedStateReport(envelope, fromAgentKey: agentKey).value
    }

    private func applyQueuedObservedStateReport(
        _ envelope: MessageEnvelope, fromAgentKey agentKey: String, inventorySession: UUID?
    ) async {
        guard observedInventorySessions[agentKey] == inventorySession else {
            app.logger.warning("Ignoring observed inventory queued by a superseded registration")
            return
        }
        var queued: CoordinationService.QueuedInventory?
        let coordination = app.coordination
        do {
            let report = try envelope.decode(as: ObservedStateReport.self)
            guard let agentID = UUID(uuidString: report.agentID) else { return }
            let database = app.db
            let pool = ObjectIdentifier(database.eventLoop)
            if inventoryPools[pool, default: InventoryPool()].active >= inventorySlotsPerLoop,
                let inventorySession, !report.vms.values.isEmpty
            {
                queued = await coordination.markQueuedInventory(
                    report, agentID: agentID, session: inventorySession)
            }
            guard await acquireInventorySlot(for: pool) else { throw CancellationError() }
            defer { releaseInventorySlot(for: pool) }
            try Task.checkCancellation()

            let doorbells = DeferredDoorbells()
            let outcome = try await InventorySessionFence.withLock(
                agentID: agentID, on: database, logger: app.logger
            ) { db -> ObservedStateApplier.UnrecognizedOutcome? in
                guard try await InventorySessionFence.current(agentID: agentID, on: db) == inventorySession else {
                    self.app.logger.warning("Ignoring observed inventory from a superseded replica session")
                    return nil
                }
                return await DeferredDoorbells.$current.withValue(doorbells) {
                    await self.applyFencedObservedStateReport(
                        envelope, fromAgentKey: agentKey, inventorySession: inventorySession,
                        doorbells: doorbells, on: db)
                }
            }
            await doorbells.deliver(on: app)
            if let outcome {
                await recordVolumeIOTelemetry(report: report, agentName: Self.displayName(forKey: agentKey))
                if outcome.authorizedTeardown || outcome.desiredStateChanged {
                    await syncDesiredState(agentId: report.agentID)
                }
                for peer in outcome.peersToSync { await syncDesiredState(agentId: peer) }
            }
        } catch is CancellationError {
            // Shutdown cancelled the lane.
        } catch {
            app.logger.error("Observed inventory session validation failed; report refused: \(error)")
        }
        if let queued { await coordination.clearQueuedInventory(queued) }
    }

    private func applyFencedObservedStateReport(
        _ envelope: MessageEnvelope, fromAgentKey agentKey: String, inventorySession: UUID?,
        doorbells: DeferredDoorbells, on db: any Database
    ) async -> ObservedStateApplier.UnrecognizedOutcome? {
        let report: ObservedStateReport
        do {
            report = try envelope.decode(as: ObservedStateReport.self)
        } catch {
            app.logger.error("Failed to decode observed-state report: \(error)")
            return nil
        }

        guard let agentUUID = UUID(uuidString: report.agentID),
            let agent = try? await Agent.find(agentUUID, on: db)
        else {
            app.logger.warning(
                "Observed-state report from unknown agent",
                metadata: ["strato.agent.claimed.id": .string(report.agentID)])
            return nil
        }
        guard agent.identity.key == agentKey else {
            app.logger.warning(
                "Observed-state report claims an agentId not owned by the authenticated connection; ignoring",
                metadata: [
                    "strato.agent.claimed.id": .string(report.agentID),
                    "strato.agent.connection.identity": .string(agentKey),
                ])
            return nil
        }

        guard !agent.administrativelyOffline else { return nil }

        let instant: ClusterInstant
        do {
            instant = try await ClusterClock.read(on: db)
        } catch {
            app.logger.warning(
                "Failed to read PostgreSQL time for observed-state report: \(error)",
                metadata: ["strato.agent.id": .string(report.agentID)])
            return nil
        }

        var inventoryCounts: [ObservedInventoryGuard.Section: ObservedInventoryGuard.Counts] = [:]
        var inventoryRefusal: String?
        let memory: ReportMemory
        do {
            memory = ReportMemory(
                settledObservations[agentKey] ?? SettledObservations(),
                versions: try await InventoryVersions.read(onAgent: report.agentID, on: db))
        } catch {
            app.logger.error(
                "Failed to read what is placed on the agent; report refused: \(error)",
                metadata: ["strato.agent.id": .string(report.agentID)])
            return nil
        }
        if (!report.hasManifestStatus || report.manifestStatus.inventoryComplete) {
            do {
                if let counts = try ObservedInventoryGuard.countsWithoutLoss(for: report, placed: memory.versions) {
                    inventoryCounts = counts
                } else {
                    inventoryCounts = try await ObservedInventoryGuard.counts(for: report, on: db)
                }
                inventoryRefusal = ObservedInventoryGuard(configuration: app.controlPlaneConfiguration).refusal(
                    counts: inventoryCounts, acceptedSections: acceptedInventorySections[agentKey] ?? [])
            } catch {
                // Failure to assess the blast radius is not permission to apply
                // it. The next report retries without spending its baseline.
                app.logger.error(
                    "Observed inventory validation failed",
                    metadata: [
                        "strato.agent.id": .string(report.agentID), "error": .string("\(error)"),
                    ])
                inventoryRefusal =
                    "Control-plane inventory guard could not validate this report; check control-plane logs. "
                    + "No workload or storage observations were applied; the next report will retry."
            }
        }
        guard observedInventorySessions[agentKey] == inventorySession else {
            app.logger.warning("Ignoring observed inventory from a superseded registration")
            return nil
        }
        inventoryHealthHeardAt[agent.name] = .now
        Telemetry.agentObservedInventoryRefused(agentName: agent.name, refused: inventoryRefusal != nil)
        let effectiveManifestStatus =
            inventoryRefusal.map {
                ObservedManifestStatus(inventoryComplete: false, quarantinedEntries: 0, reason: $0)
            } ?? report.optionalManifestStatus
        let admissionOutcome: ResourceAdmissionService.ReportOutcome
        do {
            admissionOutcome = try await ResourceAdmissionService.accept(
                report, agentID: agentUUID, sessionID: inventorySession,
                inventoryComplete: inventoryRefusal == nil
                    && (!report.hasManifestStatus || report.manifestStatus.inventoryComplete),
                on: db)
            if case .refused = admissionOutcome { return nil }
            if case .accepted(let released) = admissionOutcome {
                // Durable net resources and claim removal committed first. A
                // failed release only leaves conservative double charging.
                for key in released {
                    await app.coordination.releaseReservation(agentId: report.agentID, vmId: key)
                }
            }
        } catch {
            app.logger.warning("Resource admission report transaction failed; retaining claims: \(error)")
            return nil
        }
        var agentChanged = applyReportedManifestStatus(effectiveManifestStatus, to: agent, at: instant)

        // Reports carry the same resource snapshot as heartbeats; keep the
        // scheduler's view fresh from whichever arrives without re-saving an
        // identical row a second time.
        if applyPeriodicAgentState(
            report.resources,
            dependencyObservations: nil,
            hostResourceTelemetry: report.optionalHostResourceTelemetry,
            to: agent,
            at: instant)
        {
            agentChanged = true
        }
        let previousBlockedReason = agent.updateBlockedReason
        let previousFailureReason = agent.updateFailureReason
        let wasSettingUpHost = agent.updateHealthBaseline?.isSettingUpHost
        applyReportedUpdateStatus(report.optionalAgentUpdateStatus, to: agent, at: instant)
        if agent.updateBlockedReason != previousBlockedReason
            || agent.updateFailureReason != previousFailureReason
            || agent.updateHealthBaseline?.isSettingUpHost != wasSettingUpHost
        {
            agentChanged = true
            agent.lastHeartbeat = instant.date
        }
        if applyReportedTeardownRefusal(
            report.optionalTeardownRefusal, to: agent, at: instant)
        {
            agentChanged = true
        }
        if agentChanged {
            do {
                try await saveActiveAgent(agent, on: db)
            } catch {
                app.logger.warning(
                    "Failed to persist agent resources from observed-state report: \(error)",
                    metadata: ["strato.agent.id": .string(report.agentID)])
                return nil
            }
        }

        // The report arrived over this process's socket: refresh presence
        // alongside, mirroring the heartbeat path. Reuse the inventory fence's
        // pinned connection: an app.db checkout here waits on our own lease
        // when the per-event-loop pool has only one connection.
        await refreshAgentPresenceIfNeeded(agentKey: agentKey, on: db)

        // The guard covers the whole report, before any row deletion, error
        // transition, replica removal, network merge, or reservation release.
        guard inventoryRefusal == nil else { return nil }

        // Storage inventory has its own completeness contract and transaction.
        // A malformed or unavailable disk snapshot must not prevent valid VM,
        // sandbox, volume, or network observations in this report from applying.
        if report.hasStorageDevices {
            let storageDevices = report.storageDevices.values
            do {
                try await StorageDeviceInventoryReconciler(database: db).apply(
                    storageDevices,
                    for: agent,
                    receivedAt: instant.date)
            } catch {
                app.logger.error(
                    "Failed to apply storage-device inventory: \(error)",
                    metadata: ["strato.agent.id": .string(report.agentID)])
            }
        }

        if let ceph = report.optionalCephCluster {
            do {
                if try await ManagedCephCluster.record(ceph, from: agent, at: instant, on: db) {
                    doorbells.add(scope: .sites([agent.$site.id]))
                }
            } catch {
                app.logger.error(
                    "Failed to record what an agent reported about its site's Ceph cluster: \(error)",
                    metadata: ["strato.agent.id": .string(report.agentID)])
            }
        }
        if let ceph = report.optionalCephObserver {
            do {
                try await ExternalCephObserver.record(ceph, from: agent, at: instant, on: db)
            } catch {
                app.logger.error(
                    "Failed to record a look at an external Ceph cluster: \(error)",
                    metadata: ["strato.agent.id": .string(report.agentID)])
            }
        }
        if let storage = report.optionalObjectStorage {
            do {
                for agentID in try await ObjectStorageSync.record(storage, from: agent, at: instant, on: db) {
                    doorbells.add(agentID: agentID)
                }
            } catch {
                app.logger.error(
                    "Failed to record what an agent reported about its site's object storage: \(error)",
                    metadata: ["strato.agent.id": .string(report.agentID)])
            }
        }

        do {
            // Also after a failure: it holds no entry for what was not applied.
            defer {
                if observedInventorySessions[agentKey] == inventorySession {
                    settledObservations[agentKey] = memory.settled
                }
            }
            let outcome = try await app.observedStateApplier.apply(
                report, at: instant, remembering: memory, on: db)
            if (!report.hasManifestStatus || report.manifestStatus.inventoryComplete),
                observedInventorySessions[agentKey] == inventorySession
            {
                acceptedInventorySections[agentKey, default: []].formUnion(inventoryCounts.keys)
            }
            // Level-triggered, and recorded here because this is where the
            // agent's name is: the withheld-teardown counter only fires at the
            // transition, so on its own it can't answer whether a host is
            // still holding workloads the control plane failed to describe.
            for (reason, count) in outcome.heldByReason {
                Telemetry.workloadClaimsHeld(agentName: agent.name, reason: reason, count: count)
            }
            // Applying a report can take so long that this was cleared meanwhile.
            inventoryHealthHeardAt[agent.name] = .now
            return outcome
        } catch {
            app.logger.error(
                "Failed to apply observed-state report: \(error)",
                metadata: ["strato.agent.id": .string(report.agentID)])
            return nil
        }
    }

    /// Build bounded, agent-level I/O aggregates from the same authoritative
    /// full volume report that drove convergence. Unknown/spoofed volume ids do
    /// not enter metrics: only rows currently placed on this agent are sampled.
    private func recordVolumeIOTelemetry(report: ObservedStateReport, agentName: String) async {
        guard report.hasVolumes else { return }
        let observedVolumes = report.volumes.values
        do {
            let limits = try await VolumeService.ioLimits(onAgent: report.agentID, on: app.db)
            let observedByID = Dictionary(
                observedVolumes.compactMap { observed in
                    UUID(uuidString: observed.volumeID).map { ($0, observed) }
                },
                uniquingKeysWith: { first, _ in first })
            let samples = limits.map { volumeID, configured in
                let observed = observedByID[volumeID]
                return Telemetry.VolumeIOSample(
                    configured: configured,
                    applied: observed.flatMap { $0.optionalIoLimits },
                    observedRate: observed.flatMap { $0.optionalIoObservedRate })
            }
            Telemetry.recordVolumeIO(agentName: agentName, samples: samples)
        } catch {
            app.logger.warning(
                "Failed to record volume I/O telemetry: \(error)",
                metadata: ["strato.agent.id": .string(report.agentID)])
        }
    }

    /// Folds an agent's teardown refusal (STR-98 phase 2) into its row,
    /// mutating the in-memory model for the caller's save.
    ///
    /// A refusal means the agent declined to converge teardowns a sync
    /// authorized because they would have taken out too much of the host at
    /// once. That is a standing condition, not an event: it repeats on every
    /// sync until either the batch shrinks or an operator intervenes, so it
    /// lives on the row where the UI can show it rather than only in a log.
    ///
    /// The log line and the counter are deduped on `syncId`, because the
    /// refusal rides along on *every* observed report — heartbeats included —
    /// while the agent's guard stands. Logging per report would turn one stuck
    /// refusal into thousands of `error` lines a day, which is exactly how an
    /// error level stops meaning anything. Per refused sync is the honest
    /// count; the row keeps `teardownRefusedAt` fresh either way, so the UI
    /// still shows the condition as current.
    /// Returns whether the row actually changed, so a heartbeat carrying a
    /// refusal it has already recorded costs no write.
    func applyReportedTeardownRefusal(
        _ refusal: ObservedTeardownRefusal?, to agent: Agent, at instant: ClusterInstant
    ) -> Bool {
        guard let refusal else {
            reportedTeardownRefusalSyncIds.removeValue(forKey: agent.name)
            guard agent.teardownRefusalReason != nil || agent.teardownRefusedAt != nil else {
                return false
            }
            agent.teardownRefusalReason = nil
            agent.teardownRefusedAt = nil
            return true
        }
        guard reportedTeardownRefusalSyncIds[agent.name] != refusal.syncID else {
            // Same refused sync, re-reported on a heartbeat. Already logged,
            // already counted, already on the row.
            return agent.teardownRefusalReason != refusal.reason
        }
        reportedTeardownRefusalSyncIds[agent.name] = refusal.syncID
        app.logger.error(
            "Agent refused a sync's workload teardowns",
            metadata: [
                "strato.agent.name": .string(agent.name),
                "syncId": .string(refusal.syncID),
                "requestedTeardowns": .stringConvertible(refusal.requestedTeardowns),
                "presentWorkloads": .stringConvertible(refusal.presentWorkloads),
                "reason": .string(refusal.reason),
            ])
        Telemetry.agentTeardownRefused()
        agent.teardownRefusalReason = refusal.reason
        agent.teardownRefusedAt = instant.date
        return true
    }

    /// Folds an agent's self-reported manifest status (STR-138) into its row,
    /// mutating the in-memory model for the caller's save.
    ///
    /// The manifest is the agent's only memory of what it is running. When it
    /// cannot be read the agent quarantines itself — zero advertised capacity,
    /// no convergence — and that is a standing condition an operator has to
    /// resolve on the host, so it lives on the row where the UI shows it
    /// rather than in a log line on a node nobody is looking at.
    ///
    /// Returns whether the row actually changed, so the reports that re-assert
    /// an unchanged condition on every heartbeat cost no write. The gauge is
    /// recorded on every report, changed or not: it answers "is this still
    /// happening", which a transition-only signal cannot.
    func applyReportedManifestStatus(
        _ status: ObservedManifestStatus?, to agent: Agent, at instant: ClusterInstant
    ) -> Bool {
        // Even a clean report must prove inventory arrived after the target
        // registration. Registration and generic heartbeat alone cannot do so.
        if agent.updateDesiredVersion != nil {
            agent.updateInventoryReceivedAt = instant.date
        }
        Telemetry.agentManifestUnreadable(
            agentName: agent.name, unreadable: status.map { !$0.inventoryComplete } ?? false)

        guard let status else {
            guard
                agent.manifestStatusReason != nil || agent.manifestStatusAt != nil
                    || agent.manifestInventoryComplete != nil
            else { return agent.updateDesiredVersion != nil }
            app.logger.notice(
                "Agent workload inventory is healthy again",
                metadata: ["strato.agent.name": .string(agent.name)])
            agent.manifestStatusReason = nil
            agent.manifestStatusAt = nil
            agent.manifestInventoryComplete = nil
            return true
        }

        guard
            agent.manifestStatusReason != status.reason
                || agent.manifestInventoryComplete != status.inventoryComplete
        else {
            // Persist assignment verification receipt even for unchanged status.
            return agent.updateDesiredVersion != nil
        }
        app.logger.error(
            status.inventoryComplete
                ? "Agent is holding workloads its build cannot route"
                : "Agent workload inventory is unknown or refused; it is quarantined and placing nothing",
            metadata: [
                "strato.agent.name": .string(agent.name),
                "quarantinedEntries": .stringConvertible(status.quarantinedEntries),
                "reason": .string(status.reason),
            ])
        agent.manifestStatusReason = status.reason
        agent.manifestStatusAt = instant.date
        agent.manifestInventoryComplete = status.inventoryComplete
        return true
    }

    /// Folds an agent's self-reported update status (issue #434) into its
    /// row, mutating the in-memory model for the caller's save. Reports about
    /// a version other than the row's current assignment, or about an earlier
    /// attempt at the same version, are ignored — a stale in-flight report must
    /// not be attributed to a newer rollout target or to a retry.
    func applyReportedUpdateStatus(
        _ status: ObservedAgentUpdateStatus?, to agent: Agent, at instant: ClusterInstant
    ) {
        guard let status else {
            // Nothing in the way (or nothing desired): clear a stale blocked
            // reason so the API stops surfacing it. Failures stay — they are
            // rollout state, resolved only by operator action or a new fleet target.
            agent.updateBlockedReason = nil
            return
        }
        guard let assigned = agent.updateDesiredVersion,
            AgentVersionTarget.canonical(status.targetVersion) == AgentVersionTarget.canonical(assigned)
        else { return }
        if status.hasAssignedAtMs, let assignedAt = agent.updateAssignedAtMs, status.assignedAtMs < assignedAt {
            return
        }

        switch status.disposition {
        case ObservedAgentUpdateStatus.dispositionFailed:
            // Terminal for this artifact and process lifetime: record the real
            // error instead of waiting out the budget (and, for a rollout
            // assignment, halt on it).
            agent.updateBlockedReason = nil
            if agent.updateFailureReason != status.reason {
                agent.recordUpdateFailure(status.reason)
                app.logger.error(
                    "Agent reported its assigned update failed",
                    metadata: [
                        "strato.agent.name": .string(agent.name),
                        "targetVersion": .string(status.targetVersion),
                        "reason": .string(status.reason),
                    ])
                Telemetry.agentAutoUpdateFailed(reason: "agent_reported")
            }
        default:
            // `blocked`, and — conservatively — any disposition this build
            // does not know yet.
            let isSettingUpHost = status.disposition == ObservedAgentUpdateStatus.dispositionSettingUpHost
            if isSettingUpHost {
                // Its budget starts now, after the download. This also makes the
                // rollout wait again for a parked agent whose blocker is gone.
                if agent.updateHealthBaseline?.isSettingUpHost != true, agent.updateFailureReason == nil {
                    agent.updateAttemptedAt = instant.date
                }
                agent.updateHealthBaseline?.isSettingUpHost = true
            } else {
                agent.updateHealthBaseline?.isSettingUpHost = nil
            }
            if agent.updateBlockedReason != status.reason {
                agent.updateBlockedReason = status.reason
                app.logger.info(
                    isSettingUpHost
                        ? "Agent is setting its host up"
                        : "Agent reported its assigned update as blocked",
                    metadata: [
                        "strato.agent.name": .string(agent.name),
                        "targetVersion": .string(status.targetVersion),
                        "reason": .string(status.reason),
                    ])
            }
        }
    }
}
