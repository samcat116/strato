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

/// What an operator's teardown of an agent's connection could establish.
enum AgentDisconnectOutcome: Sendable, Equatable {
    /// The replica holding the socket closed it, or this one did.
    case confirmed
    /// Nothing proves the socket is gone: no replica is recorded as holding it
    /// (coordination fails open, so that is not proof of absence), or the
    /// recorded one did not acknowledge.
    case unconfirmed
}

/// Owns agent enrollment, connection identity, heartbeat ingestion, and presence refresh.
extension AgentService {
    // MARK: - Agent Registration

    /// Registers an agent and returns its database UUID.
    ///
    /// `siteID` and `organizationScope` override what the agent's enrollment
    /// records; callers normally pass neither. Non-nil assigns (or moves) the
    /// agent; nil never clears — both assignments are durable on the agent row.
    /// A *new* agent must end up with an organization scope: agents are
    /// dedicated capacity, and an unowned agent would be invisible to every org
    /// and schedulable by no one.
    func registerAgent(
        _ message: AgentRegisterMessage,
        agentName: String,
        trustDomain: String = PlatformTrustDomain.current,
        siteID: UUID? = nil,
        organizationScope: OrganizationScope? = nil,
        inventorySessionID: UUID? = nil
    ) async throws -> UUID {
        try await registerAgent(
            message,
            identity: AgentIdentity(trustDomain: trustDomain, name: agentName),
            siteID: siteID,
            organizationScope: organizationScope,
            inventorySessionID: inventorySessionID
        )
    }

    /// Registers an agent by its full identity (trust domain + name).
    func registerAgent(
        _ message: AgentRegisterMessage,
        identity: AgentIdentity,
        siteID: UUID? = nil,
        organizationScope: OrganizationScope? = nil,
        inventorySessionID: UUID? = nil,
        afterCapturingInventorySession: (@Sendable () async -> Void)? = nil,
        afterCheckingRegistrationPredecessor: (@Sendable () async -> Void)? = nil
    ) async throws -> UUID {
        let agentName = identity.name
        let agentKey = identity.key
        let trustDomain = identity.trustDomain

        do {
            _ = try AgentProtocolCompatibility.negotiate(
                local: AgentProtocolCompatibility.localOffer, remote: message.protocolOffer,
                inventorySessionID: inventorySessionID ?? UUID())
        } catch {
            Telemetry.agentRegistrationFailed(reason: "unsupported_protocol")
            throw AgentServiceError.unsupportedProtocolVersion(
                agentName: agentName, version: Int(message.protocolOffer.major))
        }

        let db = app.db
        // Capture the predecessor at the first registration DB read. A late
        // completion on another replica cannot replace a session that changed
        // while enrollment/resource work was in flight.
        let sql = try db.requireSQL()
        let predecessor = try await sql.raw(
            "SELECT id, inventory_session_id FROM agents WHERE trust_domain = \(bind: trustDomain) AND name = \(bind: agentName)"
        ).first()
        let capturedAgentID = try predecessor?.decode(column: "id", as: UUID.self)
        let token = try predecessor?.decode(column: "inventory_session_id", as: UUID?.self)
        let registrationExpectation = InventorySessionExpectation.matches(token ?? nil)
        if inventorySessionID != nil, observedInventorySessions[agentKey] == inventorySessionID,
            token ?? nil != inventorySessionID
        {
            throw Abort(.conflict, reason: "The registered socket was superseded by another replica")
        }
        await afterCapturingInventorySession?()
        let targetAgentID = capturedAgentID ?? UUID()
        let session = inventorySessionID ?? UUID()
        let result: RegistrationPersistence
        do {
            result = try await inInventoryOrder(for: agentKey) {
                let result = try await InventorySessionFence.withLock(
                    agentID: targetAgentID, on: db, logger: self.app.logger
                ) { connection in
                    try await connection.transaction { tx in
                        try await self.persistAgentRegistration(
                            message, identity: identity,
                            siteID: siteID, organizationScope: organizationScope,
                            targetAgentID: targetAgentID, capturedAgentID: capturedAgentID,
                            expectation: registrationExpectation, session: session,
                            afterCheckingRegistrationPredecessor: afterCheckingRegistrationPredecessor, on: tx)
                    }
                }
                await self.activateRegistrationSession(session, for: agentKey)
                return result
            }
        } catch
            where DatabaseTransactionFailure.uniqueConstraint(error)
            == "uq:agents.trust_domain+agents.name"
        {
            // The first registration of a new agent, which it sent to
            // another replica at the same time, won.
            throw Abort(.conflict, reason: "The agent has just registered on another connection")
        }
        let agent = result.agent
        let agentUUID = targetAgentID
        let previousDependencyObservations = result.previousDependencyObservations
        let dependencyObservations = result.dependencyObservations
        let registrationInstant = result.registrationInstant

        // Attach the UUID to the live socket so local routing (console and
        // exec streams) can resolve it without a database read. No-op when no
        // socket exists (tests).
        app.websocketManager.associate(agentKey: agentKey, agentId: agentUUID.uuidString)

        // Publish presence to the coordination store so every control-plane
        // process — not just the one holding this socket — can see the agent.
        await refreshAgentPresenceIfNeeded(agentKey: agentKey, force: true)

        Telemetry.agentConnected()
        Telemetry.recordRemovedDependenciesUnavailable(
            agentName: agent.name,
            previousObservations: previousDependencyObservations,
            currentObservations: dependencyObservations)
        for observation in dependencyObservations {
            Telemetry.recordDependency(
                agentName: agent.name,
                observation: observation,
                receivedAt: registrationInstant.date,
                at: registrationInstant)
        }
        await WebhookEvents.emitAgentPresence(
            agent: agent, connected: true, reason: "registered", on: db, logger: app.logger)
        app.logger.info(
            "Agent registered",
            metadata: [
                "strato.agent.id": .string(agentUUID.uuidString),
                "strato.agent.identity": .string(agentKey),
                "hostname": .string(message.hostname),
                "version": .string(message.version),
            ])

        return agentUUID
    }

    /// The bare agent name inside an identity key, for logs and metric labels
    /// (a full SPIFFE ID would change every existing dashboard's series).
    nonisolated static func displayName(forKey agentKey: String) -> String {
        AgentIdentity(key: agentKey)?.name ?? agentKey
    }

    /// Resolve an agent's database UUID from its identity key: the local
    /// socket's registration first (no I/O), the database otherwise.
    func agentId(forKey agentKey: String) async -> String? {
        if let local = app.websocketManager.agentId(agentKey: agentKey) {
            return local
        }
        guard let identity = AgentIdentity(key: agentKey), let db = app.liveDB else { return nil }
        let agent = try? await Agent.query(on: db)
            .filter(\.$trustDomain == identity.trustDomain)
            .filter(\.$name == identity.name)
            .first()
        return agent?.id?.uuidString
    }

    /// The sources whose VM is currently assigned to the agent authenticated as
    /// `agentKey`. Used to reject VM logs tagged with a VM the reporting agent
    /// doesn't own — otherwise a compromised agent could forge log entries for
    /// another tenant's VM.
    func vmsOwnedByAgents(_ sources: [AgentLogSource]) async throws -> Set<AgentLogSource> {
        try await sourcesOwnedByAgents(sources) { ids, db in
            try await VM.query(on: db).filter(\.$id ~~ ids).field(\.$id).field(\.$hypervisorId).all()
                .map { (try $0.requireID(), $0.hypervisorId) }
        }
    }

    /// The sandbox counterpart of `vmsOwnedByAgents`.
    func sandboxesOwnedByAgents(_ sources: [AgentLogSource]) async throws -> Set<AgentLogSource> {
        try await sourcesOwnedByAgents(sources) { ids, db in
            try await Sandbox.query(on: db).filter(\.$id ~~ ids).field(\.$id).field(\.$hypervisorId).all()
                .map { (try $0.requireID(), $0.hypervisorId) }
        }
    }

    /// One query for the workloads, and one for the agents only if some have no
    /// socket on this replica any more.
    private func sourcesOwnedByAgents(
        _ sources: [AgentLogSource],
        hosts: (_ workloadIDs: [UUID], _ db: any Database) async throws -> [(UUID, String?)]
    ) async throws -> Set<AgentLogSource> {
        guard let db = app.liveDB else { throw CancellationError() }
        var agentIDs: [String: String] = [:]
        var remote: [String: AgentIdentity] = [:]
        for key in Set(sources.map(\.agentKey)) {
            if let local = app.websocketManager.agentId(agentKey: key) {
                agentIDs[key] = local
            } else if let identity = AgentIdentity(key: key) {
                remote[key] = identity
            }
        }
        if !remote.isEmpty {
            // Names repeat across trust domains, so the whole identity decides.
            let agents = try await Agent.query(on: db).filter(\.$name ~~ Set(remote.values.map(\.name)))
                .field(\.$id).field(\.$name).field(\.$trustDomain).all()
            let idByIdentity = Dictionary(
                uniqueKeysWithValues: try agents.map { ($0.identity, try $0.requireID().uuidString) })
            for (key, identity) in remote { agentIDs[key] = idByIdentity[identity] }
        }

        let workloadIDs = Set(
            sources.filter { agentIDs[$0.agentKey] != nil }.compactMap { UUID(uuidString: $0.resourceID) })
        guard !workloadIDs.isEmpty else { return [] }
        let hostByWorkload = Dictionary(uniqueKeysWithValues: try await hosts(Array(workloadIDs), db))
        return Set(
            sources.filter { source in
                guard let agentID = agentIDs[source.agentKey], let id = UUID(uuidString: source.resourceID) else {
                    return false
                }
                return hostByWorkload[id] == agentID
            })
    }

    /// Resolve an agent's identity key from its database UUID: the local
    /// socket's registration first (no I/O), the database otherwise.
    func agentKey(forId agentId: String) async -> String? {
        if let local = app.websocketManager.agentKey(agentId: agentId) {
            return local
        }
        guard let agentUUID = UUID(uuidString: agentId) else { return nil }
        let agent = try? await Agent.find(agentUUID, on: app.db)
        return agent?.identity.key
    }

    /// `session` is the one the sending socket registered. The frame is handled
    /// off the serial lane, so a restarted agent can register again before it
    /// runs; it then belongs to a connection that is already gone.
    func unregisterAgent(
        _ agentId: String, fromAgentKey connectionAgentKey: String, inventorySession session: UUID
    ) async throws {
        let db = app.db

        // Resolve the target and confirm it belongs to the authenticated
        // connection. Without this an agent could pass another agent's id in the
        // message body and force *that* agent offline (cross-tenant DoS) — the
        // same ownership guard the heartbeat/observed-state handlers enforce.
        guard let agentUUID = UUID(uuidString: agentId),
            let claimed = try await Agent.find(agentUUID, on: db)
        else {
            app.logger.warning(
                "Unregister for unknown agent; ignoring",
                metadata: ["strato.agent.claimed.id": .string(agentId)])
            return
        }

        guard claimed.identity.key == connectionAgentKey else {
            app.logger.warning(
                "Unregister claims an agentId not owned by the authenticated connection; ignoring",
                metadata: [
                    "strato.agent.claimed.id": .string(agentId),
                    "strato.agent.claimed.identity": .string(claimed.identity.key),
                    "strato.agent.connection.identity": .string(connectionAgentKey),
                ])
            return
        }

        let agentKey = connectionAgentKey
        guard let agent = try await endConnection(session: session, for: agentKey, clearingPresence: true) else {
            app.logger.info(
                "Ignoring an unregister from a connection the agent has already replaced",
                metadata: ["strato.agent.id": .string(agentId)])
            return
        }

        _ = app.websocketManager.closeConnection(agentKey: agentKey, code: .normalClosure)
        // The eventual socket close skips its cleanup once the connection is
        // gone (`removeClosedConnection(ifCurrent:)` no longer matches), so console
        // and attached exec sessions must be torn down here for the
        // graceful-unregister path. Captured commands remain pending because a
        // terminal frame may already be in flight; their deadline is the safe
        // failure backstop.
        app.consoleSessionManager.closeAllSessions(forAgent: agentKey, reason: "agent unregistered")
        app.agentSessionRelay.agentLost(agentKey: agentKey, reason: "agent unregistered")
        await app.guestExecSessionManager.closeAllSessions(
            forAgent: agentKey, reason: "agent unregistered")
        await app.sandboxStreams.closeAll(forAgent: agentKey, reason: "agent unregistered")

        Telemetry.agentDisconnected(reason: "unregister")
        Telemetry.recordDependenciesUnavailable(
            agentName: agent.name, observations: agent.dependencyObservations)
        Telemetry.removeGuestIdentityHealth(agentID: agentId)
        await WebhookEvents.emitAgentPresence(
            agent: agent, connected: false, reason: "unregistered", on: db, logger: app.logger)
        app.logger.info("Agent unregistered", metadata: ["strato.agent.id": .string(agentId)])
    }

    /// Tear down an agent's in-memory state from an operator action
    /// (deregister, force-offline).
    ///
    /// Takes an `AgentIdentity` rather than a `String` **on purpose**. This
    /// used to be an unlabeled `String`, so a bare `agent.name` could be passed
    /// silently — and since nothing is keyed by name any more, the lookup below
    /// missed and every teardown step was skipped. A dedicated type makes that
    /// mistake a compile error rather than a silent no-op.
    ///
    /// Callers commit the durable change first, so this never throws: an
    /// unreachable agent is the usual reason to run it, and not knowing whether
    /// a socket closed does not undo what was saved. The caller must report an
    /// `.unconfirmed` outcome rather than claim the agent disconnected.
    func forceUnregisterAgent(_ identity: AgentIdentity) async -> AgentDisconnectOutcome {
        let agentKey = identity.key
        // Capture routing before local cleanup clears claims. This works even
        // after the agent row and enrollment have been deleted.
        let owner = await app.coordination.agentRoute(agentKey: agentKey)
        // Coordination fails open: a missing route cannot prove a remote
        // socket is absent. A known local connection can still be revoked.
        let hasLocalConnection = app.websocketManager.getConnection(agentKey: agentKey) != nil
        var outcome: AgentDisconnectOutcome = owner == nil && !hasLocalConnection ? .unconfirmed : .confirmed
        do {
            if let owner, owner != app.replicaID {
                try await app.replicaBridge.disconnectAgent(agentKey: agentKey, owner: owner)
            }
        } catch {
            outcome = .unconfirmed
            app.logger.error("Agent revocation acknowledgement failed: \(error)")
        }
        await disconnectLocalAgent(agentKey: agentKey)
        if let owner {
            await app.coordination.clearAgentRoute(agentKey: agentKey, replicaId: owner)
        }
        if outcome == .unconfirmed {
            app.logger.warning(
                "Agent revocation is durable, but its disconnect was not confirmed",
                metadata: ["strato.agent.identity": .string(agentKey)])
        }
        return outcome
    }

    /// The bridge calls only this local half; never route a received RPC again.
    func disconnectLocalAgent(agentKey: String) async {
        await app.websocketManager.closeConnection(agentKey: agentKey)?.value
        app.consoleSessionManager.closeAllSessions(forAgent: agentKey, reason: "agent revoked")
        app.agentSessionRelay.agentLost(agentKey: agentKey, reason: "agent revoked")
        // Revocation also ends sessions relayed from here, in case the replica
        // that holds the socket can't be reached.
        await app.guestExecSessionManager.closeAllSessions(
            forAgent: agentKey, reason: "agent revoked", includingRelayed: true)
        await app.sandboxStreams.closeAll(forAgent: agentKey, reason: "agent revoked")
        // Captured commands retain their terminal-event/deadline contract.
        await endObservedInventorySession(for: agentKey)
        presenceRefreshedAt.removeValue(forKey: agentKey)
        routeRefreshedAt.removeValue(forKey: agentKey)
        await app.coordination.clearAgentPresence(agentKey: agentKey)
        await app.replicaBridge.clearRoute(agentKey: agentKey)
        // Telemetry is conditional; a missing/deleted row must never skip the
        // identity-keyed teardown above.
        do {
            if let identity = AgentIdentity(key: agentKey),
                let agent = try await Agent.query(on: app.db)
                    .filter(\.$trustDomain == identity.trustDomain)
                    .filter(\.$name == identity.name).first()
            {
                Telemetry.recordDependenciesUnavailable(
                    agentName: agent.name, observations: agent.dependencyObservations)
                if let agentID = agent.id?.uuidString { Telemetry.removeGuestIdentityHealth(agentID: agentID) }
            }
        } catch {
            app.logger.warning("Unable to project revoked agent dependency telemetry: \(error)")
        }
        app.logger.info("Agent revoked", metadata: ["strato.agent.identity": .string(agentKey)])
    }

    /// Socket-close cleanup for the connection that registered `session`.
    ///
    /// The close handler's `removeClosedConnection(ifCurrent:)` only drops a
    /// close whose successor already holds the local socket map. The agent can
    /// still reconnect after that check, here or on another replica, so this
    /// changes nothing unless the agent's registered session is still `session`.
    ///
    /// Presence and routes can't stand in for the session. Presence has no owner,
    /// so this replica's own refresh would keep a dead agent online for a TTL,
    /// and a route names a replica rather than a connection.
    ///
    /// A socket that closes before it registers never put the agent online, and
    /// leaves its row alone. The stale-heartbeat sweep covers an agent whose
    /// earlier connection died without a close, and one whose cleanup a shutdown
    /// cuts short.
    func removeAgent(_ agentKey: String, inventorySession session: UUID) async {
        Telemetry.agentDisconnected(reason: "connection_closed")

        // Do not fail captured commands from this close. A terminal frame may
        // belong to a successor connection; the durable command deadline
        // handles executions that are truly abandoned.
        do {
            guard let agent = try await endConnection(session: session, for: agentKey, clearingPresence: false) else {
                app.logger.debug(
                    "Closed connection is not the agent's registered one; leaving its status alone",
                    metadata: ["strato.agent.identity": .string(agentKey)])
                return
            }
            Telemetry.recordDependenciesUnavailable(
                agentName: agent.name, observations: agent.dependencyObservations)
            if let agentID = agent.id?.uuidString {
                Telemetry.removeGuestIdentityHealth(agentID: agentID)
            }
            guard let db = app.liveDB else { return }
            await WebhookEvents.emitAgentPresence(
                agent: agent, connected: false, reason: "connection_closed", on: db, logger: app.logger)
        } catch is CancellationError {
            app.logger.debug(
                "Shutdown cut short the cleanup after a closed connection",
                metadata: ["strato.agent.identity": .string(agentKey)])
        } catch {
            app.logger.error("Failed to update agent offline status in database: \(error)")
        }
    }

    /// End the session one connection registered and mark its agent offline.
    /// Returns nil, changing nothing durable, when the agent's registered
    /// session is a different one or the agent is gone.
    ///
    /// Queued behind the agent's other inventory operations, registration
    /// included, so the local cleanup can't touch a successor on this replica.
    private func endConnection(
        session: UUID, for agentKey: String, clearingPresence: Bool
    ) async throws -> Agent? {
        try await inInventoryOrder(for: agentKey) {
            try await self.endQueuedInventorySession(
                session: session, for: agentKey, reason: clearingPresence ? .unregister : .closed)
        }
    }

    enum InventorySessionEnd { case unregister, closed, revoked }

    /// Called on the inventory queue. Revocation alone rotates the fence and
    /// invalidates admission. Only a connection close also changes presence.
    func endQueuedInventorySession(
        session: UUID, for agentKey: String, reason: InventorySessionEnd
    ) async throws -> Agent? {
        if observedInventorySessions[agentKey] == session {
            observedInventorySessions.removeValue(forKey: agentKey)
            acceptedInventorySections.removeValue(forKey: agentKey)
            settledObservations.removeValue(forKey: agentKey)
            if reason != .revoked {
                presenceRefreshedAt.removeValue(forKey: agentKey)
                routeRefreshedAt.removeValue(forKey: agentKey)
                await app.replicaBridge.clearRoute(agentKey: agentKey)
            }
        }
        guard let id = await agentId(forKey: agentKey), let agentID = UUID(uuidString: id) else { return nil }
        guard let database = app.liveDB else { throw CancellationError() }
        return try await InventorySessionFence.withLock(agentID: agentID, on: database, logger: app.logger) { db in
            // Registration takes the same lock, so no successor can commit
            // between this check and the write below.
            guard try await InventorySessionFence.current(agentID: agentID, on: db) == session else { return nil }
            let agent = try await db.transaction { tx -> Agent? in
                try await InventorySessionFence.replace(UUID(), agentID: agentID, on: tx)
                try await ResourceAdmissionService.invalidateSession(agentID: agentID, on: tx)
                guard reason != .revoked, let agent = try await Agent.find(agentID, on: tx) else { return nil }
                agent.status = .offline
                try await agent.save(on: tx)
                return agent
            }
            if reason == .unregister { await self.app.coordination.clearAgentPresence(agentKey: agentKey) }
            return agent
        }
    }

    /// `agentKey` identifies the authenticated connection the heartbeat arrived on;
    /// the claimed `agentId` must belong to it, so one agent cannot drive another
    /// agent's resource tracking or VM reconciliation.
    func updateAgentHeartbeat(_ message: AgentHeartbeatMessage, fromAgentKey agentKey: String) async throws {
        let session = observedInventorySessions[agentKey]
        try await updateAgentHeartbeat(message, fromAgentKey: agentKey, inventorySession: session)
    }

    /// Network callers supply the immutable session captured by their socket,
    /// never a fresh lookup using the identity shared by successor connections.
    func updateAgentHeartbeat(
        _ message: AgentHeartbeatMessage, fromAgentKey agentKey: String, inventorySession session: UUID?
    ) async throws {
        guard let agentID = UUID(uuidString: message.agentID), observedInventorySessions[agentKey] == session else {
            return
        }
        let changesUplink = try await InventorySessionFence.withLock(
            agentID: agentID, on: app.db, logger: app.logger
        ) { db in
            guard try await InventorySessionFence.current(agentID: agentID, on: db) == session else { return false }
            return try await self.applyFencedHeartbeat(message, fromAgentKey: agentKey, on: db)
        }
        // After the lock: the doorbell reads from the pool, and this lease can be
        // its only connection.
        if changesUplink {
            // NAT64 filters and resolvers also run on hosts other than the controller.
            do {
                if let siteID = try await Agent.find(agentID, on: app.db)?.$site.id,
                    try await Site.find(siteID, on: app.db)?.nat64 == .gateway
                {
                    for id in try await Agent.query(on: app.db).filter(\.$site.$id == siteID).all(\.$id) {
                        await ringDesiredStateDoorbell(agentId: id.uuidString)
                    }
                    return
                }
            } catch {
                app.logger.warning("Cannot notify NAT64 hosts of a change in uplink health: \(error)")
            }
            await syncDesiredState(agentId: agentID.uuidString)
        }
    }

    /// Returns whether what agents are sent about their site's network may have
    /// changed with it.
    private func applyFencedHeartbeat(
        _ message: AgentHeartbeatMessage, fromAgentKey agentKey: String, on db: any Database
    ) async throws -> Bool {
        let instant = try await ClusterClock.read(on: db)
        guard let agentUUID = UUID(uuidString: message.agentID),
            let agent = try await Agent.find(agentUUID, on: db)
        else {
            app.logger.warning(
                "Received heartbeat from unknown agent",
                metadata: ["strato.agent.claimed.id": .string(message.agentID)])
            return false
        }

        guard agent.identity.key == agentKey else {
            app.logger.warning(
                "Heartbeat claims an agentId not owned by the authenticated connection; ignoring",
                metadata: [
                    "strato.agent.claimed.id": .string(message.agentID),
                    "strato.agent.claimed.identity": .string(agent.identity.key),
                    "strato.agent.connection.identity": .string(agentKey),
                ])
            return false
        }

        // The database row is the registry (issue #261), but the heartbeat
        // and observed report carry the same snapshot on the same cadence.
        // Persist only real resource/status changes or one heartbeat per half
        // TTL so identical pairs do not churn the row.
        // Once coherent reporting is established, unordered heartbeat capacity
        // cannot overwrite the accepted accounting snapshot. The existing
        // session fence serializes this read/save with reports and reconnects.
        let accepted = try await AgentResourceAdmission.find(agentUUID, on: db)?.state.resources
        let stateChanged = applyPeriodicAgentState(
            accepted ?? message.resources,
            dependencyObservations: message.dependencyObservations.values,
            hostResourceTelemetry: message.optionalHostResourceTelemetry,
            to: agent,
            at: instant)
        guard !agent.administrativelyOffline else { return false }
        if let agentID = agent.id?.uuidString {
            let health = message.optionalGuestIdentityHealth
            Telemetry.recordGuestIdentityHealth(agentID: agentID, health: health)
            guestIdentityReportedAt[agentID] = health == nil ? nil : .now
        }
        // An agent can fail to send its inventory and still be connected here.
        // What it last said then stands.
        if inventoryHealthHeardAt[agent.name] != nil { inventoryHealthHeardAt[agent.name] = .now }
        let changesUplink = applyUplinkFacts(message, to: agent)
        let changesPorts = message.hasNetworkPorts && message.networkPorts.values != agent.networkPorts
        if changesPorts { agent.networkPorts = message.networkPorts.values }
        let changesSetup = message.hasHostSetup && message.hostSetup != agent.hostSetup
        if changesSetup { agent.hostSetup = message.hostSetup }
        let certificateHealth = message.optionalGuestIdentityHealth.map(GuestCertificateHealth.init)
        let changesCertificates = certificateHealth != agent.guestCertificateHealth
        if changesCertificates { agent.guestCertificateHealth = certificateHealth }
        if stateChanged || changesUplink || changesPorts || changesSetup || changesCertificates {
            try await saveActiveAgent(agent, on: db)
        }
        if let answer = message.optionalUpdatePreview, let preview = agent.updatePreview,
            preview.answeredAt == nil, preview.requestedAtMs == answer.requestedAtMs
        {
            try await preview.answer(with: answer, from: agentUUID, at: instant, on: db)
        }

        // Refresh the agent's presence key so its liveness stays visible
        // cluster-wide, not just to the process holding this socket.
        await refreshAgentPresenceIfNeeded(agentKey: agentKey, on: db)

        app.logger.debug("Agent heartbeat updated", metadata: ["strato.agent.id": .string(message.agentID)])
        return changesUplink
    }

    /// Forget what agents said about their guests' certificates and their
    /// inventory once they have been quiet for as long as makes an agent offline.
    /// A connection can hang without closing, and the agent may be with another
    /// replica by then, or have been marked offline by it.
    func forgetQuietAgentReports(
        at now: ContinuousClock.Instant = .now, factory: (any MetricsFactory)? = nil
    ) {
        for (agentID, reportedAt) in guestIdentityReportedAt
        where now - reportedAt > .seconds(AgentMaintenanceLoop.staleHeartbeatSeconds) {
            Telemetry.removeGuestIdentityHealth(agentID: agentID, factory: factory)
            guestIdentityReportedAt[agentID] = nil
        }
        for (agentName, heardAt) in inventoryHealthHeardAt
        where now - heardAt > .seconds(AgentMaintenanceLoop.staleHeartbeatSeconds) {
            Telemetry.removeAgentInventoryHealth(agentName: agentName, factory: factory)
            inventoryHealthHeardAt[agentName] = nil
        }
    }

    /// Absent means that the agent hasn't looked since it started, not that the
    /// answer is gone. Otherwise every restart would move gateways.
    private func applyUplinkFacts(_ message: AgentHeartbeatMessage, to agent: Agent) -> Bool {
        let chassisName = message.optionalChassisName ?? agent.ovnChassisName
        let uplinkReady = message.optionalUplinkReady ?? agent.uplinkReady
        let nat64Ready = message.optionalNat64Ready ?? agent.nat64Ready
        let addresses = message.hasHostAddresses ? message.hostAddresses.values : agent.hostAddresses
        let databaseSite =
            message.optionalNetworkDatabaseSiteID.flatMap(UUID.init(uuidString:)) ?? agent.networkDatabaseSiteID
        guard
            chassisName != agent.ovnChassisName || uplinkReady != agent.uplinkReady || addresses != agent.hostAddresses
                || databaseSite != agent.networkDatabaseSiteID || nat64Ready != agent.nat64Ready
        else { return false }
        agent.ovnChassisName = chassisName
        agent.uplinkReady = uplinkReady
        agent.nat64Ready = nat64Ready
        agent.hostAddresses = addresses
        agent.networkDatabaseSiteID = databaseSite
        return true
    }

    /// Serialize report writes with the operator's durable state transition.
    /// Re-read under a row lock rather than trusting the pre-await snapshot.
    func saveActiveAgent(_ agent: Agent, on db: any Database) async throws {
        try await db.transaction { tx in
            let sql = try tx.requireSQL()
            if let id = agent.id, agent.$id.exists {
                guard
                    let row = try await sql.raw(
                        "SELECT administratively_offline FROM agents WHERE id = \(bind: id) FOR UPDATE"
                    ).first()
                else { throw Abort(.forbidden, reason: "Agent was deregistered") }
                guard try !row.decode(column: "administratively_offline", as: Bool.self) else {
                    throw Abort(.forbidden, reason: "Agent is administratively offline")
                }
            }
            try await agent.save(on: tx)
        }
    }

    /// Apply the mutable fields from a periodic agent report. A real state
    /// change always persists and refreshes `lastHeartbeat`; otherwise the
    /// timestamp advances at half the presence TTL.
    func applyPeriodicAgentState(
        _ resources: AgentResources,
        dependencyObservations: [NodeDependencyObservation]?,
        hostResourceTelemetry: HostResourceTelemetry? = nil,
        to agent: Agent,
        at instant: ClusterInstant
    ) -> Bool {
        guard !agent.administrativelyOffline else { return false }
        var changed = agent.updateAvailableResources(resources)
        if resources.hasMemoryAccounting, let agentID = agent.id?.uuidString {
            Telemetry.recordHostMemoryAccounting(agentID: agentID, accounting: resources.memoryAccounting)
        }
        let now = instant.date
        if let dependencyObservations {
            let storedObservations = normalizedDependencyObservations(
                agent.dependencyObservations, agentName: agent.name)
            let incomingObservations = normalizedDependencyObservations(
                dependencyObservations, agentName: agent.name)
            let previous = Dictionary(uniqueKeysWithValues: storedObservations.map { ($0.id, $0) })
            if agent.dependencyObservations != incomingObservations {
                agent.dependencyObservations = incomingObservations
                changed = true
            }
            agent.dependencyObservationsReceivedAt = now
            for observation in incomingObservations {
                Telemetry.recordDependency(
                    agentName: agent.name,
                    observation: observation,
                    receivedAt: now,
                    at: instant)
                if previous[observation.id]?.functionalState != observation.functionalState
                    || previous[observation.id].flatMap({ $0.optionalReason?.code })
                        != observation.optionalReason?.code
                {
                    app.logger.log(
                        level: observation.functionalState == .unhealthy ? .error : .info,
                        "Agent dependency state changed",
                        metadata: [
                            "strato.agent.name": .string(agent.name),
                            "dependency": .string(observation.id.protocolValue),
                            "state": .string(observation.functionalState.protocolValue),
                            "reasonCode": .string(
                                observation.hasReason ? observation.reason.code.protocolValue : "none"),
                        ])
                }
            }
        }
        if let hostResourceTelemetry {
            if let agentID = agent.id?.uuidString {
                Telemetry.recordHostResourceTelemetry(
                    agentID: agentID,
                    telemetry: hostResourceTelemetry)
            }
            if agent.resourceTelemetry != hostResourceTelemetry {
                agent.resourceTelemetry = hostResourceTelemetry
                agent.resourceTelemetryReceivedAt = now
                changed = true
            }
        }
        if agent.status != .online {
            agent.status = .online
            changed = true
        }

        let heartbeatDue =
            agent.lastHeartbeat.map {
                now.timeIntervalSince($0) >= Self.databaseHeartbeatRefreshInterval
            } ?? true
        if changed || heartbeatDue {
            agent.lastHeartbeat = now
            return true
        }
        return false
    }

    /// Canonicalize an agent-controlled wire array before it is indexed or
    /// persisted. A dependency ID names one registry module, so duplicate IDs
    /// are malformed; retaining the freshest sample keeps ingestion resilient
    /// without letting array order replace newer health with older health.
    func normalizedDependencyObservations(
        _ observations: [NodeDependencyObservation],
        agentName: String
    ) -> [NodeDependencyObservation] {
        let normalized = Self.normalizedDependencyObservations(observations)
        guard normalized.count != observations.count else { return normalized }

        var seen = Set<NodeDependencyID>()
        let duplicateIDs = Set(
            observations.compactMap { observation in
                seen.insert(observation.id).inserted ? nil : observation.id.protocolValue
            }
        ).sorted()
        app.logger.warning(
            "Agent reported duplicate dependency observations; retaining the freshest sample",
            metadata: [
                "strato.agent.name": .string(agentName),
                "dependencyIds": .array(duplicateIDs.map { .string($0) }),
            ])
        return normalized
    }

    /// Pure test seam for the dependency-observation wire invariant.
    static func normalizedDependencyObservations(
        _ observations: [NodeDependencyObservation]
    ) -> [NodeDependencyObservation] {
        var orderedIDs: [NodeDependencyID] = []
        var byID: [NodeDependencyID: NodeDependencyObservation] = [:]
        for observation in observations {
            guard let current = byID[observation.id] else {
                orderedIDs.append(observation.id)
                byID[observation.id] = observation
                continue
            }
            if observation.checkedAt.date >= current.checkedAt.date {
                byID[observation.id] = observation
            }
        }
        return orderedIDs.compactMap { byID[$0] }
    }

    /// Refresh the agent's presence and local-socket route at most once per
    /// half TTL. Their success timestamps are independent: either failed write
    /// retries on the next incoming frame even when the other one landed.
    /// Callers holding an inventory fence pass its pinned database so the
    /// lookup cannot borrow a second connection from the same pool.
    func refreshAgentPresenceIfNeeded(
        agentKey: String, force: Bool = false, on database: (any Database)? = nil
    ) async {
        guard let identity = AgentIdentity(key: agentKey),
            let agent = try? await Agent.query(on: database ?? app.db)
                .filter(\.$trustDomain == identity.trustDomain)
                .filter(\.$name == identity.name).first(),
            !agent.administrativelyOffline
        else { return }
        let now = ContinuousClock.now
        let presenceDue =
            force
            || presenceRefreshedAt[agentKey].map {
                $0.duration(to: now) >= Self.presenceRefreshInterval
            } ?? true
        let routeDue =
            force
            || routeRefreshedAt[agentKey].map {
                $0.duration(to: now) >= Self.presenceRefreshInterval
            } ?? true

        if presenceDue, await app.coordination.recordAgentPresence(agentKey: agentKey) {
            presenceRefreshedAt[agentKey] = now
        }

        if routeDue, app.websocketManager.getConnection(agentKey: agentKey) != nil,
            await app.replicaBridge.recordRoute(agentKey: agentKey)
        {
            routeRefreshedAt[agentKey] = now
        }
    }
}

extension AgentService {

    private struct RegistrationPersistence: Sendable {
        let agent: Agent
        let previousDependencyObservations: [NodeDependencyObservation]
        let dependencyObservations: [NodeDependencyObservation]
        let registrationInstant: ClusterInstant
    }

    private func activateRegistrationSession(_ session: UUID, for agentKey: String) {
        observedInventorySessions[agentKey] = session
        acceptedInventorySections.removeValue(forKey: agentKey)
    }

    /// Metadata, designation, enrollment and inventory ownership commit together.
    /// Check the predecessor before any registration-derived durable write.
    private func persistAgentRegistration(
        _ message: AgentRegisterMessage, identity: AgentIdentity,
        siteID: UUID?, organizationScope: OrganizationScope?, targetAgentID: UUID,
        capturedAgentID: UUID?, expectation: InventorySessionExpectation, session: UUID,
        afterCheckingRegistrationPredecessor: (@Sendable () async -> Void)?, on db: any Database
    ) async throws -> RegistrationPersistence {
        let agentName = identity.name
        let agentKey = identity.key
        let trustDomain = identity.trustDomain
        let sql = try db.requireSQL()
        let current = try await sql.raw(
            "SELECT id, inventory_session_id, administratively_offline FROM agents WHERE trust_domain = \(bind: trustDomain) AND name = \(bind: agentName) FOR UPDATE"
        ).first()
        let currentID = try current?.decode(column: "id", as: UUID.self)
        guard currentID == capturedAgentID else {
            throw Abort(.conflict, reason: "Agent registration identity changed while in flight")
        }
        if case .matches(let expected) = expectation,
            try current?.decode(column: "inventory_session_id", as: UUID?.self) ?? nil != expected
        {
            throw Abort(.conflict, reason: "Agent registration was superseded while in flight")
        }
        if try current?.decode(column: "administratively_offline", as: Bool.self) == true {
            throw Abort(.forbidden, reason: "Agent is administratively offline")
        }
        await afterCheckingRegistrationPredecessor?()
        var organizationScope = organizationScope
        var siteID = siteID
        let dependencyObservations = normalizedDependencyObservations(
            message.dependencyObservations.values, agentName: agentName)
        let registrationInstant = try await ClusterClock.read(on: db)
        // Set when this registration creates the agent row, so the enrollment it
        // drew its scope from can be marked used after a successful save.
        var newAgentEnrollment: AgentEnrollment?
        var previousDependencyObservations: [NodeDependencyObservation] = []

        // Find existing agent or create new one
        let agent: Agent
        let existingAgent = try await Agent.query(on: db)
            .filter(\.$trustDomain == trustDomain)
            .filter(\.$name == agentName)
            .first()
        // An absent predecessor locks no row. Under READ COMMITTED this
        // statement can see another replica's newly inserted agent. Never
        // adopt that row under our independently generated agent UUID.
        guard existingAgent?.id == capturedAgentID else {
            throw Abort(.conflict, reason: "Agent registration identity changed while in flight")
        }
        if let existingAgent {
            guard !existingAgent.administrativelyOffline else {
                throw Abort(.forbidden, reason: "Agent is administratively offline")
            }
            // Update existing agent
            agent = existingAgent
            previousDependencyObservations = existingAgent.dependencyObservations
            if siteID == nil { siteID = existingAgent.$site.id }
            if existingAgent.version != message.version {
                // The visible confirmation that a self-update (issue #432)
                // landed: the restarted binary re-registers under its name
                // with the new build version.
                app.logger.notice(
                    "Agent re-registered with a new version",
                    metadata: [
                        "strato.agent.name": .string(agentName),
                        "previousVersion": .string(existingAgent.version),
                        "version": .string(message.version),
                    ])
                // It compared the host with the earlier version's list.
                agent.hostSetup = nil
            }
            agent.apply(
                registration: message,
                dependencyObservations: dependencyObservations,
                receivedAt: registrationInstant.date)
        } else {
            // A brand-new agent takes its scope and site placement from the
            // enrollment an operator created for this name: agents authenticate
            // by SVID and carry no credential that could convey either. Existing
            // agents deliberately skip this — both are durable on the agent row,
            // and re-reading the enrollment on every reconnect would fight an
            // operator who has since moved the agent to another site.
            let enrollment = try await AgentEnrollment.query(on: db)
                .filter(\.$trustDomain == trustDomain)
                .filter(\.$agentName == agentName)
                .sort(\.$createdAt, .descending)
                .first()
            if organizationScope == nil { organizationScope = enrollment?.organizationScope }
            if siteID == nil { siteID = enrollment?.siteID }

            guard organizationScope != nil else {
                Telemetry.agentRegistrationFailed(reason: "missing_organization_scope")
                throw AgentServiceError.missingOrganizationScope(agentName: agentName)
            }
            guard let siteID else {
                throw Abort(.badRequest, reason: "Agent enrollment requires a site")
            }
            // Create new agent
            agent = Agent.from(
                registration: message,
                name: agentName,
                siteID: siteID,
                dependencyObservations: dependencyObservations,
                at: registrationInstant,
                trustDomain: trustDomain)
            newAgentEnrollment = enrollment
        }

        let previousScope = agent.organizationScope
        if let organizationScope, previousScope != organizationScope {
            // A token-driven org change moves dedicated capacity between
            // tenants, so it must honor the same drain invariant as a site
            // change: never move an agent that still hosts VMs (they belong to
            // the old org's projects and would be stranded on foreign
            // hardware). An agent assigned to a site can't change org either —
            // the site's whole OVN deployment belongs to one org. Refusals are
            // logged, not fatal; the agent registers with its previous scope.
            var refusalReason: String?
            if agent.id != nil {
                refusalReason = "agent organization is fixed by its required site"
            }
            if let refusalReason {
                app.logger.error(
                    "Ignoring enrollment organization assignment: \(refusalReason)",
                    metadata: ["strato.agent.identity": .string(agentKey)])
            } else {
                agent.organizationScope = organizationScope
            }
        }

        if let siteID, agent.$site.id != siteID {
            // A token-driven site change must honor the same invariants as the
            // sites API's assign/remove endpoints, or the token becomes a
            // bypass. Never move a site's designated network controller (the
            // old site would point at a non-member and its networks would
            // silently stop being reconciled), and never move an agent that
            // still hosts VMs (their networks would drop out of the NB that
            // has been realizing them). Refusals are logged, not fatal — the
            // agent still registers with its previous site intact. (A
            // brand-new agent row has no id yet and trips neither guard.)
            var refusalReason: String?
            if let agentID = agent.id {
                let controllerships =
                    try await Site.query(on: db)
                    .filter(\.$networkControllerAgent.$id == agentID)
                    .filter(\.$id != siteID)
                    .count()
                if controllerships > 0 {
                    refusalReason = "agent is another site's network controller"
                } else {
                    let hostedVMs = try await VM.query(on: db)
                        .filter(\.$hypervisorId == agentID.uuidString)
                        .count()
                    let hostedSandboxes = try await Sandbox.query(on: db)
                        .filter(\.$hypervisorId == agentID.uuidString)
                        .count()
                    if hostedVMs > 0 {
                        refusalReason = "agent hosts \(hostedVMs) VM(s); drain it first"
                    } else if hostedSandboxes > 0 {
                        refusalReason = "agent hosts \(hostedSandboxes) sandbox(es); drain it first"
                    }
                }
            }
            // A site is one OVN deployment owned by one scope; its members
            // must live within that scope (sibling-OU agents included — see
            // the sites API's assignAgent, which this token path must match).
            if refusalReason == nil {
                let siteScope = try await Site.find(siteID, on: db)?.organizationScope
                let agentScope = agent.organizationScope
                let contained: Bool
                if let siteScope, let agentScope {
                    contained = try await siteScope.contains(agentScope, on: db)
                } else {
                    contained = false
                }
                if !contained {
                    refusalReason = "site's organization scope does not contain the agent's"
                }
            }
            if refusalReason == nil,
                !message.protocolOffer.capabilities.contains(AgentProtocolCompatibility.nat64),
                let mode = try await Site.find(siteID, on: db)?.nat64, mode != .off
            {
                refusalReason = "agent is too old for the site's NAT64 settings"
            }
            if refusalReason == nil,
                !message.protocolOffer.capabilities.contains(AgentProtocolCompatibility.ipv6OnlyNetworks),
                try await IPv6OnlyNetworkSupport.siteHasIPv6OnlyNetwork(siteID, on: db)
            {
                refusalReason = "agent is too old for the site's networks without IPv4"
            }
            if let refusalReason {
                app.logger.error(
                    "Ignoring enrollment site assignment: \(refusalReason)",
                    metadata: ["strato.agent.identity": .string(agentKey), "requestedSite": .string(siteID.uuidString)])
            } else {
                agent.$site.id = siteID
            }
        }

        if agent.id == nil { agent.id = targetAgentID }
        try await saveActiveAgent(agent, on: db)

        // Record that the node completed its first registration. Bootstrap
        // redemption already erased the token hash atomically before minting
        // the node credential, so this informational save cannot reopen the
        // credential even if it fails. The enrollment row remains as the
        // durable scope record.
        if let enrollment = newAgentEnrollment, !enrollment.isUsed {
            enrollment.markAsUsed()
            do {
                try await enrollment.save(on: db)
            } catch {
                app.logger.warning(
                    "Failed to mark agent enrollment as used",
                    metadata: ["strato.agent.identity": .string(agentKey), "error": .string("\(error)")])
            }
        }

        try await InventorySessionFence.replace(session, agentID: targetAgentID, on: db)
        try await AgentProtocolSession.persist(
            message.protocolOffer, agentID: targetAgentID, sessionID: session, on: db)

        // A site with no designated network controller reconciles no topology
        // at all, so the first OVN-capable node to join one takes the job
        // (issue #743). Without this the common single-node deployment — new
        // org, its default site, one enrolled node — comes up with switches
        // authored by nobody and every VM parked on a logical switch that
        // never appears, with no API-visible symptom. An existing designation
        // is never displaced. The sync pushed right after this registration
        // carries the new controller its authoritative topology.
        //
        // Re-validation runs first: every condition the designation was made
        // under is a property of *this* registration, and an agent that came
        // back in user-mode or on a rolled-back binary would otherwise keep the
        // job while authoring nothing (issue #833). The job goes to an eligible
        // peer that is online, or else to the next one that registers.
        //
        // Both ask what the agent offers, so they follow its protocol session.
        let persistedSiteID = agent.$site.id
        await SiteNetworkAuthority.revalidateDesignation(
            agent: agent, siteID: persistedSiteID, at: registrationInstant, on: db, logger: app.logger)
        await SiteNetworkAuthority.designateIfUnset(
            agent: agent, siteID: persistedSiteID, at: registrationInstant, on: db, logger: app.logger)

        try await ResourceAdmissionService.invalidateSession(agentID: targetAgentID, on: db)
        return RegistrationPersistence(
            agent: agent, previousDependencyObservations: previousDependencyObservations,
            dependencyObservations: dependencyObservations, registrationInstant: registrationInstant)
    }
    // MARK: - Agent Status

    /// Every agent known to the cluster, from the shared registry. Rows are
    /// written by whichever replica hears from an agent, so this view is the
    /// same on all replicas.
    func getAgentList() async -> [Agent] {
        do {
            return try await Agent.query(on: app.db).all()
        } catch {
            app.logger.error("Failed to load agent list from database: \(error)")
            return []
        }
    }

    func getAgentInfo(_ agentId: String) async -> Agent? {
        guard let agentUUID = UUID(uuidString: agentId) else { return nil }
        return try? await Agent.find(agentUUID, on: app.db)
    }
}
