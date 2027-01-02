import Foundation
import Fluent
import Metrics
import SQLKit
import StratoShared
import Vapor

/// What every replica does on a timer.
///
/// Two loops share the actor. Watching the agents' heartbeats has a schedule of
/// its own, so that an agent is missed in time however long the sweeps take.
actor AgentMaintenanceLoop {
    private enum Schedule: String, CaseIterable {
        case liveness, sweeps
    }

    let app: Application
    private let interval: Duration
    private var tasks: [Schedule: Task<Void, Never>] = [:]
    var isShutDown = false
    var idleSuspensionCursor: UUID?
    private var autoUpdateTargetOverride: String?
    private var autoUpdateLimitsOverride: AgentUpdateLimits?
    private var organizationsWithTrustBundles: Set<UUID> = []
    private var agentsWithPresence: Set<String> = []
    private var sitesWithControllerHealth: Set<String> = []

    /// An agent that hasn't been heard for longer than this is offline.
    static let staleHeartbeatSeconds = 60

    /// Silent agents that are looked up and marked together. A replica that dies
    /// loses the events of one batch at most.
    static let staleAgentBatchSize = 50

    init(app: Application, interval: Duration) {
        self.app = app
        self.interval = interval
    }

    func start() {
        guard !isShutDown, tasks.isEmpty, !app.didShutdown else { return }
        startHeartbeatMonitoring()
    }

    func shutdown() async {
        isShutDown = true
        for task in tasks.values { task.cancel() }
        for task in tasks.values { await task.value }
        tasks = [:]
    }

    func setAutoUpdateTargetForTesting(_ target: String?) {
        autoUpdateTargetOverride = target
    }

    func setAutoUpdateLimitsForTesting(_ limits: AgentUpdateLimits) {
        autoUpdateLimitsOverride = limits
    }

    var autoUpdateLimits: AgentUpdateLimits {
        autoUpdateLimitsOverride ?? AgentUpdateLimits(configuration: app.controlPlaneConfiguration)
    }

    var autoUpdateTarget: String? {
        autoUpdateTargetOverride
            ?? AgentVersionTarget.version(configuration: app.controlPlaneConfiguration)
    }

    // MARK: - Heartbeat Monitoring

    /// Whether the loops are currently armed. Test seam for verifying that
    /// the shutdown hook tears them down.
    var isHeartbeatActive: Bool {
        !tasks.isEmpty
    }

    private func startHeartbeatMonitoring() {
        // Don't (re)arm the loop if shutdown already raced ahead of init.
        guard !isShutDown else { return }
        repeating(.liveness) { [self] _ in
            try await withBackgroundSpan("agent liveness") { try await checkLiveness() }
        }
        repeating(.sweeps) { [self] tick in
            try await withBackgroundSpan("maintenance") { try await runSweeps(number: tick) }
        }
    }

    /// Starts a pass every `interval`, counted from the start of the last one. A
    /// pass that takes longer is followed by the next at once, and the ones it
    /// missed are left out.
    private func repeating(_ schedule: Schedule, _ pass: @escaping (_ tick: Int) async throws -> Void) {
        tasks[schedule] = Task {
            var tick = 0
            var due = ContinuousClock.now.advanced(by: interval)
            while !Task.isCancelled {
                do {
                    try await Task.sleep(until: due)
                    tick &+= 1
                    let started = ContinuousClock.now
                    Telemetry.recordMaintenanceDelay(schedule: schedule.rawValue, late: due.duration(to: started))
                    due = started.advanced(by: interval)

                    // Shutdown cancels mid-tick and awaits the loop; checking
                    // between steps keeps the remaining app-touching work (and
                    // shutdown's wait) as short as possible. The application
                    // check is the last line of defense for a loop that
                    // somehow outlives its app: every step below touches
                    // app.db or app storage, which is a process-killing fatal
                    // error (not a throw) after core teardown.
                    try self.checkTickPreconditions()
                    try await pass(tick)
                } catch {
                    if !Task.isCancelled {
                        app.logger.error("Error in the \(schedule.rawValue) loop: \(error)")
                    }
                    // A dead application never comes back: exit rather than
                    // spin on a loop whose every step would be skipped.
                    if app.didShutdown { return }
                }
            }
        }
    }

    /// One pass of both loops, one after the other. The loops themselves never
    /// wait for each other.
    func runTick(
        number tick: Int,
        metricsFactory: (any MetricsFactory)? = nil,
        localTime: @Sendable () -> Date = { Date() }
    ) async throws {
        try await checkLiveness(metricsFactory: metricsFactory)
        try checkTickPreconditions()
        try await runSweeps(number: tick, metricsFactory: metricsFactory, localTime: localTime)
    }

    /// Runs one step of a pass and records how long it took.
    private func stage(
        _ name: String, factory: (any MetricsFactory)?, _ work: () async throws -> Void
    ) async throws {
        try checkTickPreconditions()
        let started = ContinuousClock.now
        defer {
            Telemetry.recordMaintenanceStage(name, took: started.duration(to: .now), factory: factory)
        }
        try await work()
    }

    /// Marks silent agents offline and exports which ones are up.
    private func checkLiveness(metricsFactory: (any MetricsFactory)? = nil) async throws {
        try await stage("stale_agents", factory: metricsFactory) { await checkStaleAgents() }
        try await stage("fleet_state", factory: metricsFactory) { await recordFleetState(factory: metricsFactory) }
        try await stage("quiet_agents", factory: metricsFactory) { await app.agentService.forgetQuietAgentReports() }
    }

    /// Runs every sweep against one PostgreSQL-sourced instant. The
    /// database query is deliberately above every sweep so another replica's
    /// wall clock can neither fail a healthy mutation nor expire data early.
    private func runSweeps(
        number tick: Int,
        metricsFactory: (any MetricsFactory)? = nil,
        localTime: @Sendable () -> Date = { Date() }
    ) async throws {
        let instant = try await ClusterClock.read(on: app.db, localTime: localTime)
        Telemetry.recordControlPlaneClockOffset(
            seconds: instant.localClockOffsetSeconds,
            factory: metricsFactory)
        if abs(instant.localClockOffsetSeconds) > ClusterClock.warningOffsetSeconds {
            app.logger.warning(
                "Control-plane wall clock differs from PostgreSQL",
                metadata: [
                    "offsetSeconds": .stringConvertible(instant.localClockOffsetSeconds),
                    "destructiveSweepLimitSeconds": .stringConvertible(
                        ClusterClock.destructiveSweepOffsetLimitSeconds),
                ])
        }

        func stage(_ name: String, _ work: () async throws -> Void) async throws {
            try await self.stage(name, factory: metricsFactory, work)
        }
        try await stage("trust_bundles") { await recordGuestTrustBundles() }
        try await stage("subscriptions") { await app.replicaBridge.verifySubscriptions() }
        try await stage("stuck_convergence") { await sweepStuckConvergence(at: instant) }
        try await stage("divergence") { await sweepSteadyStateDivergence(at: instant) }
        try await stage("volume_attachments") { await sweepStrandedVolumeAttachments() }
        try await stage("ceph_volumes") { await sweepUnplacedCephVolumes() }
        try await stage("ceph_image_bases") { await CephImageBaseService(app: app).sweep() }
        try await stage("object_storage") { await ObjectStorageAuthority.sweep(app: app, at: instant) }
        try await stage("migrations") { await VMMigrationService(app: app).sweep(at: instant) }
        try await stage("drains") { await AgentDrainService(app: app).sweep() }
        try await stage("orphaned_deletes") { await sweepOrphanedTerminatingResources(at: instant) }
        try await stage("idle_sandboxes") { await sweepIdleSandboxes(at: instant) }
        try await stage("expired_sandboxes") { await sweepExpiredSandboxes(at: instant) }
        try await stage("snapshot_retention") { await SnapshotRetentionSweep.run(app: app, at: instant) }
        try await stage("snapshot_exports") { await VolumeSnapshotExportService.sweep(app: app) }
        // Image storage durability (STR-367, STR-369). Both judge time only
        // by PostgreSQL's `now()` and claim rows atomically, so every replica
        // runs them without a sweep lock.
        try await stage("image_objects") { await ImageObjectCleanup.sweep(app: app) }
        try await stage("image_imports") { await ImageImportLease.recoverAbandoned(app: app) }
        try checkTickPreconditions()

        // Prune expired idempotency keys every 120 ticks. Its predicate uses
        // PostgreSQL `now()` directly, so it needs no bound tick instant.
        if tick % 120 == 0 {
            do {
                let deleted = try await IdempotencyService.sweepExpired(on: app.db)
                if deleted > 0 {
                    app.logger.info(
                        "Idempotency retention sweep pruned expired keys",
                        metadata: ["deleted": .stringConvertible(deleted)])
                }
            } catch {
                app.logger.error("Idempotency retention sweep failed: \(error)")
            }
        }

        try checkTickPreconditions()
        if tick % 120 == 0, instant.permitsDestructiveSweeps {
            do {
                try await OrganizationInvitation.query(on: app.db)
                    .filter(\.$expiresAt <= instant.date)
                    .delete()
            } catch {
                app.logger.error("Organization invitation cleanup failed: \(error)")
            }
            do {
                try await ServiceAccountAccessToken.query(on: app.db)
                    .filter(\.$expiresAt <= instant.date)
                    .delete()
            } catch {
                app.logger.error("Service account token cleanup failed: \(error)")
            }
        }

        try await stage("agent_updates") { await sweepAgentAutoUpdates(at: instant) }
        try checkTickPreconditions()
        do { try await VMExecSessionLimits.prune(on: app.db) } catch {
            app.logger.warning("Could not prune expired VM exec presence: \(error)")
        }
    }

    /// Exports which agents are online, which sites have a working network
    /// controller, and how many DNS zones are on for outside clients.
    ///
    /// Every replica reads this from the database on every tick, so all of them
    /// export the same. A control plane that restarts still reports an agent that
    /// was already down, and a deleted agent or site is no longer reported.
    ///
    /// `fixedInstant` is for tests. See `instantAfterReading`.
    func recordFleetState(at fixedInstant: ClusterInstant? = nil, factory: (any MetricsFactory)? = nil) async {
        do {
            let agents = try await Agent.query(on: app.db).all()
            let sites = try await Site.query(on: app.db).all()
            let instant = try await instantAfterReading(fixedInstant)

            // An enrollment that no host has used yet isn't an outage, and an
            // operator who forced an agent offline already knows. Names are
            // unique per trust domain only: one label covers both agents, so
            // it reports the one that is down.
            var agentUp: [String: Bool] = [:]
            for agent in agents where agent.lastHeartbeat != nil && !agent.administrativelyOffline {
                agentUp[agent.name, default: true] =
                    agentUp[agent.name, default: true] && Self.isUp(agent, at: instant)
            }
            for (name, up) in agentUp {
                Telemetry.recordAgentUp(agentName: name, up: up, factory: factory)
            }
            for gone in agentsWithPresence.subtracting(agentUp.keys) {
                Telemetry.removeAgentUp(agentName: gone, factory: factory)
            }
            agentsWithPresence = Set(agentUp.keys)

            let sitesNeedingController = Set(
                agents.filter { $0.networkCapability == NetworkCapability.overlay.protocolValue }
                    .compactMap(\.$site.id))
            var controllerUp: [String: Bool] = [:]
            for site in sites {
                if let controllerID = site.$networkControllerAgent.id {
                    let controller = agents.first { $0.id == controllerID }
                    controllerUp[site.name] =
                        controller.map {
                            Self.isUp($0, at: instant) && SiteNetworkAuthority.canAuthorTopology($0, at: instant)
                        } ?? false
                } else if let siteID = site.id, sitesNeedingController.contains(siteID) {
                    controllerUp[site.name] = false
                }
            }
            for (name, up) in controllerUp {
                Telemetry.recordSiteNetworkControllerUp(site: name, up: up, factory: factory)
            }
            for gone in sitesWithControllerHealth.subtracting(controllerUp.keys) {
                Telemetry.removeSiteNetworkControllerUp(site: gone, factory: factory)
            }
            sitesWithControllerHealth = Set(controllerUp.keys)
            Telemetry.recordFleetStateRead(at: instant.date, factory: factory)
        } catch {
            app.logger.warning("Could not read agents and sites for metrics: \(error)")
        }

        // The DNS exporter is a process of its own and takes its metrics with it
        // when it stops. This says that somebody still needs it. After an error
        // the last count stays: the exporter needs the same table, so its outage
        // may be the one to report.
        do {
            let zones = try await DNSZone.query(on: app.db).filter(\.$inboundEnabled == true).count()
            Telemetry.recordInboundDNSZones(count: zones, factory: factory)
        } catch {
            app.logger.warning("Could not count the DNS zones for outside clients for metrics: \(error)")
        }
    }

    /// The status covers a connection that just closed, whose last heartbeat is
    /// still recent. The heartbeat covers an agent that no sweep has marked yet.
    private static func isUp(_ agent: Agent, at instant: ClusterInstant) -> Bool {
        agent.status == .online && agent.isOnline(at: instant)
    }

    /// Every replica reads these from the database, so that all export the same
    /// and none keeps an organization that another one deleted.
    func recordGuestTrustBundles(factory: (any MetricsFactory)? = nil) async {
        do {
            let domains = try await OrgTrustDomain.query(on: app.db).filter(\.$phase == .active).all()
            for domain in domains {
                Telemetry.recordGuestTrustBundle(
                    organizationID: domain.organizationID, sequence: domain.bundleSequence, factory: factory)
            }
            let current = Set(domains.map(\.organizationID))
            for gone in organizationsWithTrustBundles.subtracting(current) {
                Telemetry.removeGuestTrustBundle(organizationID: gone, factory: factory)
            }
            organizationsWithTrustBundles = current
        } catch {
            app.logger.warning("Could not read the organizations' trust bundles for metrics: \(error)")
        }
    }

    /// Throws when the current tick must stop: the task was cancelled, the
    /// service shut down, or the application itself has been torn down.
    func checkTickPreconditions() throws {
        try Task.checkCancellation()
        guard !isShutDown, !app.didShutdown else {
            throw CancellationError()
        }
    }

    /// The instant at which to judge heartbeats that were just read. The tick's own
    /// instant is from before the read, so a heartbeat that arrived in between would
    /// look like one from the future.
    private func instantAfterReading(_ fixed: ClusterInstant?) async throws -> ClusterInstant {
        if let fixed { return fixed }
        return try await ClusterClock.read(on: app.db)
    }

    /// Internal so tests can drive one monitor pass without waiting for the timer,
    /// and at an instant of their choice.
    func checkStaleAgents(
        at fixedInstant: ClusterInstant? = nil,
        dependencyMetricsFactory: (any MetricsFactory)? = nil
    ) async {
        // Shutdown sets this before cancelling the loop; a tick that already
        // slipped past its sleep must not start a database sweep it doesn't
        // need to finish. The app-level check is a backstop for loops armed
        // outside the lifecycle handler's reach: touching `app.db` after
        // core teardown is a process-killing fatal error, not a throw.
        guard !isShutDown, !app.didShutdown else { return }

        let staleThreshold = TimeInterval(Self.staleHeartbeatSeconds)

        do {
            let sql = try app.db.requireSQL()
            let heartbeats = try await sql.raw(
                "SELECT id, trust_domain, name, last_heartbeat FROM agents WHERE status = 'online'"
            ).all(decoding: HeartbeatRow.self)
            let now = try await instantAfterReading(fixedInstant).date

            // Export per-agent heartbeat staleness as a gauge every cycle so
            // alerting can watch an agent go quiet before the sweep removes
            // it. Every heartbeat lands in the database regardless of which
            // replica received it, so `last_heartbeat` is the cluster view.
            for agent in heartbeats {
                guard let lastHeartbeat = agent.lastHeartbeat else { continue }
                Telemetry.recordHeartbeatStaleness(
                    agentName: agent.name,
                    seconds: now.timeIntervalSince(lastHeartbeat)
                )
            }

            let silent = heartbeats.filter { agent in
                let heartbeatAge = agent.lastHeartbeat.map { now.timeIntervalSince($0) } ?? .infinity
                // A future heartbeat was stamped by a legacy replica's local
                // clock. It is not evidence of current liveness and must fail
                // closed until a cluster-clock heartbeat replaces it.
                return heartbeatAge < 0 || heartbeatAge > staleThreshold
            }

            // Not gated on a sweep lock even though the state is shared: the
            // offline write is idempotent, and the presence check keeps
            // replicas from disagreeing — an agent heartbeating through any
            // replica keeps a live presence key and is skipped.
            var presenceStoreAnswers = true
            for start in stride(from: 0, to: silent.count, by: Self.staleAgentBatchSize) {
                guard !Task.isCancelled, !isShutDown, !app.didShutdown else { return }
                var batch = Array(silent[start..<min(start + Self.staleAgentBatchSize, silent.count)])

                // A live presence key means *some* replica is hearing from
                // the agent even though the row hasn't been touched — e.g. a
                // write raced this read. When the store can't answer, fall
                // back to the heartbeat-age verdict alone, for the rest of the
                // pass too: each further question could cost its whole deadline.
                if presenceStoreAnswers {
                    if let present = await app.coordination.agentPresence(agentKeys: batch.map(\.identity.key)) {
                        batch = zip(batch, present).filter { !$0.1 }.map(\.0)
                    } else {
                        presenceStoreAnswers = false
                    }
                }
                guard !batch.isEmpty else { continue }

                // Only one replica may report the loss: subscribers get an event
                // for it. A heartbeat that landed since the read wins, too.
                let claimed = try await Self.claimStale(batch.map(\.id), on: sql)
                guard !claimed.isEmpty else { continue }
                for agent in try await Agent.query(on: app.db).filter(\.$id ~~ claimed).all() {
                    Telemetry.recordDependenciesUnavailable(
                        agentName: agent.name,
                        observations: agent.dependencyObservations,
                        factory: dependencyMetricsFactory)

                    Telemetry.agentDisconnected(reason: "stale")
                    await WebhookEvents.emitAgentPresence(
                        agent: agent, connected: false, reason: "stale", on: app.db, logger: app.logger)
                    app.logger.info(
                        "Agent heartbeat stale past threshold; marked offline",
                        metadata: ["strato.agent.name": .string(agent.name)])
                }
                await warnAboutSiteNetworkControllers(among: claimed)
            }
        } catch {
            app.logger.error("Stale-agent sweep failed: \(error)")
        }
    }

    private struct HeartbeatRow: Decodable {
        let id: UUID
        let trustDomain: String
        let name: String
        let lastHeartbeat: Date?

        var identity: AgentIdentity { AgentIdentity(trustDomain: trustDomain, name: name) }

        enum CodingKeys: String, CodingKey {
            case id, name
            case trustDomain = "trust_domain"
            case lastHeartbeat = "last_heartbeat"
        }
    }

    private struct ClaimedAgent: Decodable { let id: UUID }

    /// Marks these agents offline, except those that another replica just did or
    /// that sent a newer heartbeat. Returns the ones this call marked.
    ///
    /// Compares with the clock at the time of the write. By then the sweep may
    /// have waited for other agents, and against any earlier instant a heartbeat
    /// that arrived meanwhile would look like one from the future.
    ///
    /// A row that somebody else holds is left for the next pass: it is another
    /// replica's claim or a sign of life, and waiting for it would hold up the
    /// rest of the batch.
    private static func claimStale(_ ids: [UUID], on sql: any SQLDatabase) async throws -> [UUID] {
        try await sql.raw(
            """
            UPDATE agents SET status = 'offline', updated_at = now()
            WHERE id IN (
                SELECT id FROM agents
                WHERE id = ANY(\(bind: ids)) AND status = 'online'
                  AND (last_heartbeat IS NULL OR last_heartbeat > clock_timestamp()
                       OR last_heartbeat < clock_timestamp() - \(bind: staleHeartbeatSeconds) * interval '1 second')
                FOR NO KEY UPDATE SKIP LOCKED)
            RETURNING id
            """
        ).all(decoding: ClaimedAgent.self).map(\.id)
    }

    /// Warns when stale agents own a site's shared network topology.
    private func warnAboutSiteNetworkControllers(among agentIDs: [UUID]) async {
        let offlineGrace = app.controlPlaneConfiguration.double(
            .siteControllerOfflineGraceSeconds)
        do {
            let controlled = try await Site.query(on: app.db)
                .filter(\.$networkControllerAgent.$id ~~ agentIDs)
                .with(\.$networkControllerAgent)
                .all()
            for site in controlled {
                app.logger.warning(
                    "Site network controller went offline; nothing authors the site's network topology until it returns",
                    metadata: [
                        "strato.agent.name": .string(site.networkControllerAgent?.name ?? ""),
                        "site": .string(site.name),
                        "graceSeconds": .stringConvertible(offlineGrace),
                    ])
            }
        } catch {
            app.logger.warning("Failed to check whether stale agents are network controllers of their site: \(error)")
        }
    }

    /// Marks overdue, unconverged resources as degraded. The claim is
    /// idempotent, so every replica may run this without a singleton lock.
    func sweepStuckConvergence(at instant: ClusterInstant) async {
        guard !isShutDown, !app.didShutdown else { return }

        let db = app.db
        do {
            try await degradeOverdue(VM.self, at: instant, on: db)
            try await degradeOverdue(Sandbox.self, at: instant, on: db)
            try await degradeOverdue(Volume.self, at: instant, on: db)
            try await degradeOverdue(VolumeSnapshot.self, at: instant, on: db)
            try await degradeOverdue(VMSnapshot.self, at: instant, on: db)
            try await degradeOverdue(SandboxSnapshot.self, at: instant, on: db)
            try await degradeOverdueSiteResource(
                schema: LogicalNetwork.schema, resourceKind: "network", at: instant, on: db)
            try await degradeOverdueSiteResource(
                schema: SecurityGroup.schema, resourceKind: "security_group", at: instant, on: db)
            try await degradeOverdueSiteResource(
                schema: CephCluster.schema, resourceKind: "ceph_cluster", authority: "storage controller",
                at: instant, on: db)
        } catch {
            app.logger.error("Stuck-convergence sweep failed: \(error)")
        }
        await app.vmCommandExecutionService.sweepStuck(at: instant)
        await VMFleetRunDispatcher.sweep(app: app)
    }

    /// Grace before a resting desired/observed mismatch becomes divergent.
    static let steadyStateDivergenceGrace: TimeInterval = 15 * 60

    struct SteadyStateDivergenceCounts: Equatable, Sendable {
        var vms = 0
        var sandboxes = 0
        var newlyDetected = 0
    }

    /// Detect steady-state divergence for workloads with no convergence
    /// deadline. The metric is level-triggered; warning logs are edge-triggered
    /// by `divergence_detected_at`, claimed atomically so every replica may run
    /// this sweep without duplicating one episode's warning.
    @discardableResult
    func sweepSteadyStateDivergence(
        at instant: ClusterInstant
    ) async -> SteadyStateDivergenceCounts {
        guard !isShutDown, !app.didShutdown else { return SteadyStateDivergenceCounts() }

        let now = instant.date
        let cutoff = now.addingTimeInterval(-Self.steadyStateDivergenceGrace)
        do {
            let sql = try app.db.requireSQL()
            let vms = try await divergentVMRows(before: cutoff, on: sql)
            let sandboxes = try await divergentSandboxRows(before: cutoff, on: sql)
            var counts = SteadyStateDivergenceCounts(vms: vms.count, sandboxes: sandboxes.count)

            Telemetry.recordDivergedWorkloads(kind: "vm", count: counts.vms)
            Telemetry.recordDivergedWorkloads(kind: "sandbox", count: counts.sandboxes)

            for row in vms where try await claimVMDivergence(row.id, at: now, before: cutoff, on: sql) {
                counts.newlyDetected += 1
                logDivergence(row, kind: "vm")
            }
            for row in sandboxes
            where try await claimSandboxDivergence(row.id, at: now, before: cutoff, on: sql) {
                counts.newlyDetected += 1
                logDivergence(row, kind: "sandbox")
            }
            return counts
        } catch {
            app.logger.error("Steady-state divergence sweep failed: \(error)")
            return SteadyStateDivergenceCounts()
        }
    }

    private struct DivergedWorkloadRow: Decodable {
        let id: UUID
        let name: String
        let desiredStatus: String
        let status: String
        let generation: Int64
        let observedGeneration: Int64
        let lastError: String?

        enum CodingKeys: String, CodingKey {
            case id, name, status, generation
            case desiredStatus = "desired_status"
            case observedGeneration = "observed_generation"
            case lastError = "last_error"
        }
    }

    private struct DivergenceClaim: Decodable { let id: UUID }

    /// A VM at rest whose observed status is not the one it was asked for: no
    /// mutation outstanding, the agent has caught up with the generation, and
    /// the two still disagree. The age test is applied separately because it
    /// takes a bound cutoff.
    ///
    /// `idx_vms_resting_divergence` is a partial index on exactly this
    /// predicate (`AddSweepPredicateIndexes`), so the sweep reads the few
    /// divergent rows and not the table. Postgres only uses it while the
    /// query's clauses match the index's; change this in step with a new
    /// index, and `SweepPredicateIndexTests` fails if they drift apart.
    static let vmRestingDivergenceSQL = """
        convergence_deadline IS NULL
        AND desired_status <> 'Absent'
        AND observed_generation >= generation
        AND NOT (
              (desired_status = 'Running' AND status = 'Running')
           OR (desired_status = 'Paused' AND status = 'Paused')
           OR (desired_status = 'Shutdown' AND status IN ('Shutdown', 'Created'))
        )
        """

    /// The sandbox counterpart of `vmRestingDivergenceSQL`, matched by
    /// `idx_sandboxes_resting_divergence` as `CountSuspendedSandboxesAsConverged`
    /// builds it. The pairs are `DesiredSandboxStatus.isSatisfied(by:)`.
    static let sandboxRestingDivergenceSQL = """
        convergence_deadline IS NULL
        AND desired_status <> 'Absent'
        AND observed_generation >= generation
        AND NOT (
              (desired_status = 'Running' AND status IN ('Running', 'Exited'))
           OR (desired_status = 'Stopped' AND status IN ('Stopped', 'Exited'))
           OR (desired_status = 'Suspended' AND status = 'Suspended')
        )
        """

    private func divergentVMRows(
        before cutoff: Date, on sql: any SQLDatabase
    ) async throws -> [DivergedWorkloadRow] {
        try await sql.raw(
            """
            SELECT id, name, desired_status, status, generation, observed_generation, last_error
            FROM vms
            WHERE \(unsafeRaw: Self.vmRestingDivergenceSQL)
              AND COALESCE(status_changed_at, created_at, updated_at) <= \(bind: cutoff)
            """
        ).all(decoding: DivergedWorkloadRow.self)
    }

    private func divergentSandboxRows(
        before cutoff: Date, on sql: any SQLDatabase
    ) async throws -> [DivergedWorkloadRow] {
        try await sql.raw(
            """
            SELECT id, name, desired_status, status, generation, observed_generation, last_error
            FROM sandboxes
            WHERE \(unsafeRaw: Self.sandboxRestingDivergenceSQL)
              AND COALESCE(status_changed_at, created_at, updated_at) <= \(bind: cutoff)
            """
        ).all(decoding: DivergedWorkloadRow.self)
    }

    private func claimVMDivergence(
        _ id: UUID, at now: Date, before cutoff: Date, on sql: any SQLDatabase
    ) async throws -> Bool {
        let rows = try await sql.raw(
            """
            UPDATE vms SET divergence_detected_at = \(bind: now)
            WHERE id = \(bind: id)
              AND divergence_detected_at IS NULL
              AND \(unsafeRaw: Self.vmRestingDivergenceSQL)
              AND COALESCE(status_changed_at, created_at, updated_at) <= \(bind: cutoff)
            RETURNING id
            """
        ).all(decoding: DivergenceClaim.self)
        return !rows.isEmpty
    }

    private func claimSandboxDivergence(
        _ id: UUID, at now: Date, before cutoff: Date, on sql: any SQLDatabase
    ) async throws -> Bool {
        let rows = try await sql.raw(
            """
            UPDATE sandboxes SET divergence_detected_at = \(bind: now)
            WHERE id = \(bind: id)
              AND divergence_detected_at IS NULL
              AND \(unsafeRaw: Self.sandboxRestingDivergenceSQL)
              AND COALESCE(status_changed_at, created_at, updated_at) <= \(bind: cutoff)
            RETURNING id
            """
        ).all(decoding: DivergenceClaim.self)
        return !rows.isEmpty
    }

    private func logDivergence(_ row: DivergedWorkloadRow, kind: String) {
        var metadata: Logger.Metadata = [
            "kind": .string(kind),
            "workloadId": .string(row.id.uuidString),
            "name": .string(row.name),
            "desiredStatus": .string(row.desiredStatus),
            "observedStatus": .string(row.status),
            "generation": .stringConvertible(row.generation),
            "observedGeneration": .stringConvertible(row.observedGeneration),
        ]
        if let lastError = row.lastError { metadata["lastError"] = .string(lastError) }
        app.logger.warning(
            "Workload remains divergent with no mutation outstanding",
            metadata: metadata)
    }

    private func degradeOverdue<R: ConvergingResource>(
        _ type: R.Type, at instant: ClusterInstant, on db: any Database
    ) async throws {
        let overdue = try await R.overdueForConvergence(at: instant, on: db)

        for resource in overdue {
            guard let id = resource.id else { continue }
            // A different replica may be waiting for admission with the
            // matching observation already in hand. Never defer an unrelated
            // generation or allow a stale inventory session to hold it open.
            if let vm = resource as? VM, let deadline = vm.convergenceDeadline,
                instant.date.timeIntervalSince(deadline) < Double(CoordinationService.QueuedInventory.graceSeconds),
                let host = vm.hypervisorId, let agentID = UUID(uuidString: host),
                let session = try? await InventorySessionFence.current(agentID: agentID, on: db),
                await app.coordination.hasQueuedObservation(
                    agentID: agentID, session: session, vmID: id, generation: vm.generation)
            {
                continue
            }
            // The mutation kind is read for one thing — whether a never-settled
            // `create` should escalate to `.error` — and comes from the audit
            // trail rather than a column on the resource, so overlapping
            // mutations cannot make it disagree with what was actually asked
            // for. A resource with no recorded mutation predates the trail;
            // `.boot` is the conservative stand-in, since it resolves nothing
            // a create would not.
            let mutation =
                try await ResourceEvent.latest(
                    .requested, resourceKind: R.operationResourceKind, resourceID: id, on: db
                )?.mutation ?? .boot

            let timeoutReason: String
            if let volume = resource as? Volume, volume.reconcilerAgentId == nil,
                volume.errorMessage == VolumeService.waitingForCephClient, !volume.isTerminating
            {
                timeoutReason = "Timed out waiting for an eligible online Ceph client to place this volume"
            } else {
                timeoutReason =
                    "Timed out: the agent did not converge to generation "
                    + "\(resource.generation) before the deadline"
            }
            let overdueGeneration = resource.generation
            let outcome = try await ResourceConvergence.recordExpiredDeadline(
                resource, mutation: mutation,
                at: instant, timeoutReason: timeoutReason, on: db)
            if case .superseded(let actualGeneration) = outcome {
                Telemetry.desiredStateWriteConflict(
                    resourceKind: R.operationResourceKind.rawValue, writer: "stuck_convergence")
                app.logger.warning(
                    "Dropped a convergence timeout after newer desired state superseded it",
                    metadata: [
                        "resourceKind": .string(R.operationResourceKind.rawValue),
                        "resourceId": .string(id.uuidString),
                        "actualGeneration": .stringConvertible(actualGeneration),
                    ])
            }
            guard outcome == .recorded else { continue }

            app.logger.warning(
                "Resource did not converge before its deadline; marked degraded",
                metadata: [
                    "resourceKind": .string(R.operationResourceKind.rawValue),
                    "resourceId": .string(id.uuidString),
                    "mutation": .string(mutation.rawValue),
                    "targetGeneration": .stringConvertible(resource.generation),
                    "observedGeneration": .stringConvertible(resource.observedGeneration),
                ])
            // The unachieved intent was abandoned at a new generation.
            guard resource.generation != overdueGeneration else { continue }
            for agentID in try await resource.placementAgentIDs(on: db) {
                await app.agentService.syncDesiredState(agentId: agentID)
            }
        }
    }

    private func degradeOverdueSiteResource(
        schema: String,
        resourceKind: String,
        authority: String = "network authority",
        at instant: ClusterInstant,
        on db: any Database
    ) async throws {
        let sql = try db.requireSQL()
        struct OverdueRow: Decodable {
            let id: UUID
            let generation: Int64
            let observedGeneration: Int64
        }
        let reason = "Timed out: the \(authority) did not report convergence before the deadline"
        let rows = try await sql.raw(
            """
            UPDATE \(ident: schema)
            SET last_error = \(bind: reason),
                failed_generation = generation,
                last_error_at = \(bind: instant.date),
                convergence_deadline = NULL
            WHERE convergence_deadline <= \(bind: instant.date)
              AND observed_generation < generation
            RETURNING id, generation, observed_generation AS "observedGeneration"
            """
        ).all(decoding: OverdueRow.self)
        for row in rows {
            app.logger.warning(
                "A site's resource did not converge before its deadline; marked degraded",
                metadata: [
                    "resourceKind": .string(resourceKind),
                    "resourceId": .string(row.id.uuidString),
                    "targetGeneration": .stringConvertible(row.generation),
                    "observedGeneration": .stringConvertible(row.observedGeneration),
                ])
        }
    }

    /// Releases volumes left holding an attachment to a VM that no longer
    /// exists (STR-129).
    ///
    /// This was the third and last half of the stuck-operation sweep, and the
    /// only one that never had anything to do with operations. The other two —
    /// failing rows past their per-kind budget, and marking transitional VMs
    /// and sandboxes `.error` — went with the table in STR-152: a mutation's
    /// deadline and the resource's own `conditions.degraded` say both things
    /// now, and `sweepStuckConvergence` writes them without a cluster lock.
    ///
    /// The VM reap releases volumes inside the delete transaction, so this
    /// should never fire — it is the backstop for a replica still running an
    /// older build during a rolling upgrade, and for any future path that
    /// removes a VM without going through the reap.
    ///
    /// No age budget, unlike the convergence sweep: nothing is in flight that
    /// could still land, and until the columns are cleared the volume names a
    /// device on a VM that does not exist. The generation bump is what makes
    /// the agent act on it — a desired entry no newer than the last one applied
    /// is dropped, so clearing the columns alone would leave the disk plugged
    /// into a guest the control plane no longer describes.
    ///
    /// Internal rather than private so tests can drive a pass directly.
}
