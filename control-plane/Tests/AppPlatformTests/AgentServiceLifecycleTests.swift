import Synchronization
import Testing
import Vapor
import Fluent
import StratoShared
import VaporTesting
import AppTestSupport
import MetricsTestKit
@testable import App

/// Regression test for the "Core not configured" crash: `AgentService` starts a
/// detached heartbeat/reconciliation loop that polls `app.db` every 30s. Without a
/// shutdown hook the loop outlives the app and faults when the timer next fires after
/// teardown — harmless as a production process exits, but a crash in the test suite,
/// where CI runs long enough for the timer to fire mid-run against a shut-down app.
@Suite("AgentService lifecycle", .serialized, .postgresFixture)
final class AgentServiceLifecycleTests {

    @Test("heartbeat monitor durably marks stale agents offline")
    func heartbeatMonitorMarksStaleAgentsOffline() async throws {
        try await withTestApp { app in
            let checkedAt = Date()
            let dependency = NodeDependencyObservation(
                id: .libvirt,
                role: .compute,
                desiredState: .required,
                ownership: .observeOnly,
                supervisorState: .active,
                compatibility: .compatible,
                functionalState: .healthy,
                checkedAt: checkedAt,
                lastHealthyAt: checkedAt,
                affectedCapabilities: [.qemuPlacement])
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Lifecycle Org")
            let agent = try await builder.createAgent(
                named: "stale-agent",
                hostname: "stale-agent.example",
                resources: AgentResources(
                    totalCPU: 8,
                    availableCPU: 8,
                    totalMemory: 16_000_000_000,
                    availableMemory: 16_000_000_000,
                    totalDisk: 100_000_000_000,
                    availableDisk: 100_000_000_000),
                dependencyObservations: [dependency],
                dependencyObservationsReceivedAt: checkedAt,
                lastHeartbeat: Date().addingTimeInterval(-120),
                organizationScope: .organization(try organization.requireID()))

            let metrics = TestMetrics()
            Telemetry.recordDependency(
                agentName: agent.name,
                observation: dependency,
                receivedAt: checkedAt,
                at: .testing(checkedAt),
                factory: metrics)
            let availability = try metrics.expectGauge(
                "strato_agent_dependency_available",
                [("agent", agent.name), ("dependency", NodeDependencyID.libvirt.protocolValue)])
            #expect(availability.lastValue == 1)

            await app.agentMaintenance.checkStaleAgents(
                at: .testing(Date()), dependencyMetricsFactory: metrics)

            let persisted = try #require(try await Agent.find(agent.id, on: app.db))
            #expect(persisted.status == .offline)
            #expect(availability.lastValue == 0)
        }
    }

    @Test("while Valkey is away, a heartbeat that arrives during the sweep keeps its agent online")
    func heartbeatDuringSweepWithoutValkey() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Outage Org")
            let organizationID = try organization.requireID()
            try await WebhookSubscription(
                organizationID: organizationID, projectID: nil, name: "presence", url: "https://example.com/hook",
                eventTypes: [.agentDisconnected], signingSecret: app.secretsEncryption.encrypt("whsec_presence"),
                createdByID: builder.createUser().requireID()
            ).save(on: app.db)
            func agent(_ name: String, heartbeatAge: TimeInterval) async throws -> UUID {
                try await builder.createAgent(
                    named: name, status: .online, lastHeartbeat: Date().addingTimeInterval(-heartbeatAge),
                    organizationScope: .organization(organizationID)
                ).requireID()
            }
            let silent = try await agent("silent", heartbeatAge: 120)
            let late = try await agent("late", heartbeatAge: 120)
            let prompt = try await agent("prompt", heartbeatAge: 20)

            // Without Valkey, each presence lookup of the sweep ends up in this
            // probe. Both agents are heard while the sweep waits for it.
            let database = app.db
            let gate = CoordinationFailureGate(
                threshold: 1, cooldown: .zero, maxCooldown: .zero,
                probe: {
                    try await database.requireSQL().raw(
                        """
                        UPDATE agents SET status = 'online', last_heartbeat = clock_timestamp()
                        WHERE id IN (\(bind: late), \(bind: prompt))
                        """
                    ).run()
                    throw StoreUnavailableError()
                })
            _ = try? await gate.run(operation: "outage") { throw StoreUnavailableError() }
            app.coordination = CoordinationService(
                store: InMemoryCoordinationStore(), logger: app.logger, failureGate: gate)

            let metrics = TestMetrics()
            try await app.agentMaintenance.runTick(number: 1, metricsFactory: metrics)

            func status(_ id: UUID) async throws -> AgentStatus? { try await Agent.find(id, on: app.db)?.status }
            #expect(try await status(silent) == .offline)
            #expect(try await status(late) == .online)
            #expect(try await status(prompt) == .online)
            #expect(try await WebhookDelivery.query(on: app.db).count() == 1)
            let up = Dictionary(
                uniqueKeysWithValues: metrics.recorders.filter { $0.label == "strato_agent_up" }
                    .map { ($0.dimensions[0].1, $0.lastValue) })
            #expect(up == ["silent": 0, "late": 1, "prompt": 1])
        }
    }

    @Test("when many hosts go silent without Valkey, one lookup is tried, and two replicas report each loss once")
    func largeOutage() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Large Outage Org")
            let organizationID = try organization.requireID()
            try await WebhookSubscription(
                organizationID: organizationID, projectID: nil, name: "presence", url: "https://example.com/hook",
                eventTypes: [.agentDisconnected], signingSecret: app.secretsEncryption.encrypt("whsec_presence"),
                createdByID: builder.createUser().requireID()
            ).save(on: app.db)
            let count = 2 * AgentMaintenanceLoop.staleAgentBatchSize + 20
            for index in 0..<count {
                _ = try await builder.createAgent(
                    named: "silent-\(index)", status: .online, lastHeartbeat: Date().addingTimeInterval(-120),
                    organizationScope: .organization(organizationID))
            }
            _ = try await builder.createAgent(
                named: "talking", status: .online, lastHeartbeat: Date(),
                organizationScope: .organization(organizationID))

            let lookups = Mutex(0)
            let gate = CoordinationFailureGate(
                threshold: 1, cooldown: .zero, maxCooldown: .zero,
                probe: {
                    lookups.withLock { $0 += 1 }
                    throw StoreUnavailableError()
                })
            _ = try? await gate.run(operation: "outage") { throw StoreUnavailableError() }
            app.coordination = CoordinationService(
                store: InMemoryCoordinationStore(), logger: app.logger, failureGate: gate)

            let replicas = (0..<2).map { _ in AgentMaintenanceLoop(app: app, interval: .seconds(3600)) }
            async let first: Void = replicas[0].checkStaleAgents()
            async let second: Void = replicas[1].checkStaleAgents()
            _ = await (first, second)
            // What one replica skipped was in the other's hands.
            #expect(try await Agent.query(on: app.db).filter(\.$status == .offline).count() == count)
            #expect(try await Agent.query(on: app.db).filter(\.$status == .online).all().map(\.name) == ["talking"])
            #expect(try await WebhookDelivery.query(on: app.db).count() == count)
            #expect(lookups.withLock { $0 } <= 2)
        }
    }

    @Test("a silent agent whose row is in use doesn't hold up the others, and is marked on the next pass")
    func busySilentAgent() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Busy Row Org")
            func agent(_ name: String) async throws -> UUID {
                try await builder.createAgent(
                    named: name, status: .online, lastHeartbeat: Date().addingTimeInterval(-120),
                    organizationScope: .organization(organization.requireID())
                ).requireID()
            }
            let busy = try await agent("busy")
            let free = try await agent("free")
            @Sendable func status(_ id: UUID) async throws -> AgentStatus? {
                try await Agent.find(id, on: app.db)?.status
            }

            try await app.db.transaction { tx in
                try await tx.requireSQL().raw("SELECT id FROM agents WHERE id = \(bind: busy) FOR UPDATE").run()
                await app.agentMaintenance.checkStaleAgents()
                #expect(try await status(free) == .offline)
                #expect(try await status(busy) == .online)
            }
            await app.agentMaintenance.checkStaleAgents()
            #expect(try await status(busy) == .offline)
        }
    }

    @Test("silent agents are noticed while another sweep is stuck")
    func livenessHasItsOwnSchedule() async throws {
        // One connection holds the lock and one waits for it.
        try await withTestApp(maxConnectionsPerEventLoop: 4) { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Stuck Sweep Org")
            let scope = OrganizationScope.organization(try organization.requireID())
            let loop = AgentMaintenanceLoop(app: app, interval: .milliseconds(20))

            @Sendable func noticeWhileSweepsWait() async throws {
                _ = try await pollUntil {
                    try await app.db.requireSQL().raw(
                        """
                        SELECT 1 FROM pg_locks
                        WHERE NOT granted AND relation = 'ceph_clusters'::regclass
                          AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
                        """
                    ).first()
                }
                let agent = try await builder.createAgent(
                    named: "silent", status: .online, lastHeartbeat: Date().addingTimeInterval(-120),
                    organizationScope: scope)
                _ = try await pollUntil {
                    try await Agent.find(agent.requireID(), on: app.db)?.status == .offline ? true : nil
                }
            }

            do {
                try await app.db.transaction { tx in
                    // The sweeps read this table, the liveness check doesn't.
                    try await tx.requireSQL().raw("LOCK TABLE ceph_clusters IN ACCESS EXCLUSIVE MODE").run()
                    await loop.start()
                    try await noticeWhileSweepsWait()
                }
            } catch {
                await loop.shutdown()
                throw error
            }
            await loop.shutdown()
        }
    }

    @Test("a heartbeat newer than the sweep's instant is no reason to mark an agent offline")
    func heartbeatAfterSweepInstant() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Busy Org")
            let agent = try await builder.createAgent(
                named: "just-heard", status: .online, lastHeartbeat: Date().addingTimeInterval(-1),
                organizationScope: .organization(try organization.requireID()))

            await app.agentMaintenance.checkStaleAgents(at: .testing(Date().addingTimeInterval(-5)))

            #expect(try await Agent.find(agent.id, on: app.db)?.status == .online)
        }
    }

    @Test("heartbeat monitor rejects a legacy future heartbeat")
    func heartbeatMonitorRejectsFutureHeartbeat() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Future Heartbeat Org")
            let agent = try await builder.createAgent(
                named: "future-heartbeat-agent",
                status: .online,
                lastHeartbeat: Date().addingTimeInterval(120),
                organizationScope: .organization(try organization.requireID()))

            await app.agentMaintenance.checkStaleAgents()

            let persisted = try #require(try await Agent.find(agent.id, on: app.db))
            #expect(persisted.status == .offline)
        }
    }

    @Test("a silent host's guest identity numbers go after a minute, and a talking one's stay")
    func quietGuestIdentityReports() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Quiet Host Org")
            let agent = try await builder.createAgent(
                named: "quiet-host", status: .online,
                organizationScope: .organization(try organization.requireID()))
            let agentID = try agent.requireID().uuidString
            let health = GuestIdentityHealth(vms: GuestIdentityKindHealth())
            func heartbeat(_ health: GuestIdentityHealth?) async throws {
                try await app.agentService.updateAgentHeartbeat(
                    AgentHeartbeatMessage(
                        agentId: agentID,
                        resources: AgentResources(
                            totalCPU: 8, availableCPU: 8, totalMemory: 1024, availableMemory: 1024,
                            totalDisk: 1024, availableDisk: 1024),
                        guestIdentityHealth: health),
                    fromAgentKey: agent.identity.key)
            }
            let metrics = TestMetrics()
            Telemetry.recordGuestIdentityHealth(agentID: agentID, health: health, factory: metrics)

            try await heartbeat(health)
            let reportedAt = try #require(await app.agentService.guestIdentityReportedAt[agentID])
            await app.agentService.forgetQuietAgentReports(
                at: reportedAt + .seconds(60), factory: metrics)
            #expect(!metrics.recorders.isEmpty)
            await app.agentService.forgetQuietAgentReports(
                at: reportedAt + .seconds(61), factory: metrics)
            #expect(metrics.recorders.isEmpty)
            #expect(await app.agentService.guestIdentityReportedAt.isEmpty)

            try await heartbeat(health)
            #expect(await app.agentService.guestIdentityReportedAt[agentID] != nil)
            try await heartbeat(nil)
            #expect(await app.agentService.guestIdentityReportedAt.isEmpty)
        }
    }

    @Test("a replica that an agent has left forgets what the agent's inventory looked like")
    func quietInventoryReports() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Moved Host Org")
            let agent = try await builder.createAgent(
                named: "moved-host", status: .online,
                organizationScope: .organization(try organization.requireID()))
            let metrics = TestMetrics()
            Telemetry.agentManifestUnreadable(agentName: agent.name, unreadable: true, factory: metrics)
            Telemetry.agentObservedInventoryRefused(agentName: agent.name, refused: true, factory: metrics)
            for reason in ObservedStateApplier.UnrecognizedOutcome().heldByReason.keys {
                Telemetry.workloadClaimsHeld(agentName: agent.name, reason: reason, count: 1, factory: metrics)
            }

            try await app.agentService.beginObservedInventorySession(for: agent.identity.key)
            let resources = AgentResources(
                totalCPU: 8, availableCPU: 8, totalMemory: 1024, availableMemory: 1024,
                totalDisk: 1024, availableDisk: 1024)
            let report = ObservedStateReport(
                agentId: try agent.requireID().uuidString, vms: [], resources: resources)
            await app.agentService.applyObservedStateReport(
                try MessageEnvelope(message: report), fromAgentKey: agent.identity.key)
            let reportedAt = try #require(await app.agentService.inventoryHealthHeardAt[agent.name])

            // Connected, but without another inventory report.
            func heartbeat() async throws {
                try await app.agentService.updateAgentHeartbeat(
                    AgentHeartbeatMessage(agentId: try agent.requireID().uuidString, resources: resources),
                    fromAgentKey: agent.identity.key)
            }
            try await heartbeat()
            let heardAt = try #require(await app.agentService.inventoryHealthHeardAt[agent.name])
            #expect(heardAt > reportedAt)

            await app.agentService.forgetQuietAgentReports(at: heardAt + .seconds(60), factory: metrics)
            #expect(metrics.recorders.count == 4)
            await app.agentService.forgetQuietAgentReports(at: heardAt + .seconds(61), factory: metrics)
            #expect(metrics.recorders.isEmpty)
            try await heartbeat()
            #expect(await app.agentService.inventoryHealthHeardAt.isEmpty)
        }
    }

    @Test("every replica exports the trust bundles in the database, and drops a deleted organization's")
    func guestTrustBundleMetrics() async throws {
        try await withTestApp { app in
            let domain = OrgTrustDomain()
            domain.organizationID = UUID()
            domain.trustDomain = "org-1.strato.local"
            domain.phase = .active
            domain.bundleSequence = 4
            try await domain.save(on: app.db)
            let organization = [("organization_id", domain.organizationID.uuidString.lowercased())]
            let loop = AgentMaintenanceLoop(app: app, interval: .seconds(3600))
            let metrics = TestMetrics()
            await loop.recordGuestTrustBundles(factory: metrics)
            #expect(try metrics.expectGauge("strato_guest_trust_bundle_sequence", organization).lastValue == 4)
            // As another replica would.
            try await OrgTrustDomain.retire(organizationID: domain.organizationID, on: app.db)
            await loop.recordGuestTrustBundles(factory: metrics)
            #expect(metrics.recorders.isEmpty)
        }
    }

    @Test("every replica exports from the database which agents are up")
    func agentPresenceMetrics() async throws {
        try await withTestApp { app in
            let now = Date()
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Presence Org")
            let scope = OrganizationScope.organization(try organization.requireID())
            func agent(
                _ name: String, trustDomain: String = "strato.local", status: AgentStatus = .online,
                heartbeatAge: TimeInterval?
            ) async throws -> Agent {
                try await builder.createAgent(
                    named: name, trustDomain: trustDomain, status: status,
                    lastHeartbeat: heartbeatAge.map { now.addingTimeInterval(-$0) }, organizationScope: scope)
            }
            _ = try await agent("healthy", heartbeatAge: 10)
            let deregistered = try await agent("lost-before-this-replica-started", status: .offline, heartbeatAge: 3600)
            _ = try await agent("just-closed", status: .offline, heartbeatAge: 1)
            _ = try await agent("silent", heartbeatAge: 61)
            _ = try await agent("never-connected", status: .connecting, heartbeatAge: nil)
            let forcedOffline = try await agent("forced-offline", heartbeatAge: 10)
            forcedOffline.administrativelyOffline = true
            try await forcedOffline.save(on: app.db)
            _ = try await agent("same-name", trustDomain: "one.example", heartbeatAge: 10)
            _ = try await agent("same-name", trustDomain: "two.example", status: .offline, heartbeatAge: 3600)

            let loop = AgentMaintenanceLoop(app: app, interval: .seconds(3600))
            let metrics = TestMetrics()
            func exported() -> [String: Double] {
                Dictionary(
                    uniqueKeysWithValues: metrics.recorders.filter { $0.label == "strato_agent_up" }
                        .map { ($0.dimensions[0].1, $0.lastValue ?? .nan) })
            }
            await loop.recordFleetState(at: .testing(now), factory: metrics)
            #expect(
                exported() == [
                    "healthy": 1, "lost-before-this-replica-started": 0, "just-closed": 0, "silent": 0,
                    "same-name": 0,
                ])

            let read = try metrics.expectGauge("strato_fleet_state_read_timestamp_seconds")
            #expect(read.lastValue == now.timeIntervalSince1970)

            // As another replica would.
            try await deregistered.delete(on: app.db)
            await loop.recordFleetState(at: .testing(now), factory: metrics)
            #expect(exported()["lost-before-this-replica-started"] == nil)
            #expect(exported().count == 4)
        }
    }

    @Test("every replica exports from the database which sites have a working network controller")
    func siteNetworkControllerMetrics() async throws {
        try await withTestApp { app in
            let now = Date()
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Controller Org")
            let scope = OrganizationScope.organization(try organization.requireID())
            let ovn = NodeDependencyObservation(
                id: .ovnOvs, role: .networking, desiredState: .required, ownership: .observeOnly,
                supervisorState: .active, compatibility: .compatible, functionalState: .healthy, checkedAt: now,
                lastHealthyAt: now, affectedCapabilities: [.overlayNetworking])
            func site(
                _ name: String, capability: NetworkCapability, status: AgentStatus = .online, designated: Bool = true
            ) async throws -> Site {
                let site = try await builder.createSite(name: name, organizationScope: scope)
                let agent = try await builder.createAgent(
                    named: "\(name)-host", status: status, networkCapability: capability,
                    dependencyObservations: [ovn], dependencyObservationsReceivedAt: now,
                    lastHeartbeat: now.addingTimeInterval(-10), siteID: try site.requireID(), organizationScope: scope)
                if designated {
                    site.$networkControllerAgent.id = try agent.requireID()
                    try await site.save(on: app.db)
                }
                return site
            }
            let working = try await site("working", capability: .overlay)
            _ = try await site("offline", capability: .overlay, status: .offline)
            _ = try await site("incapable", capability: .userMode)
            _ = try await site("undesignated", capability: .overlay, designated: false)
            _ = try await site("without-overlay", capability: .userMode, designated: false)
            _ = try await builder.createSite(name: "empty", organizationScope: scope)

            let loop = AgentMaintenanceLoop(app: app, interval: .seconds(3600))
            let metrics = TestMetrics()
            func exported() -> [String: Double] {
                Dictionary(
                    uniqueKeysWithValues: metrics.recorders
                        .filter { $0.label == "strato_site_network_controller_up" }
                        .map { ($0.dimensions[0].1, $0.lastValue ?? .nan) })
            }
            await loop.recordFleetState(at: .testing(now), factory: metrics)
            #expect(exported() == ["working": 1, "offline": 0, "incapable": 0, "undesignated": 0])

            // As another replica would.
            try await Agent.query(on: app.db).filter(\.$site.$id == working.requireID()).delete()
            try await working.delete(on: app.db)
            await loop.recordFleetState(at: .testing(now), factory: metrics)
            #expect(exported() == ["offline": 0, "incapable": 0, "undesignated": 0])
        }
    }

    @Test("only the DNS zones that are on for outside clients are counted")
    func inboundDNSZoneMetrics() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser()
            let organization = try await builder.createOrganization(name: "DNS Org")
            let project = try await builder.createProject(
                name: "DNS Project", description: "", organization: organization)
            let outside = DNSZone(
                name: "outside.internal", projectID: try project.requireID(), createdByID: try user.requireID())
            outside.inboundEnabled = true
            try await outside.save(on: app.db)
            try await DNSZone(
                name: "inside.internal", projectID: project.requireID(), createdByID: user.requireID()
            ).save(on: app.db)

            let loop = AgentMaintenanceLoop(app: app, interval: .seconds(3600))
            let metrics = TestMetrics()
            await loop.recordFleetState(at: .testing(Date()), factory: metrics)
            let zones = try metrics.expectGauge("strato_dns_inbound_zones")
            #expect(zones.lastValue == 1)

            outside.inboundEnabled = false
            try await outside.save(on: app.db)
            await loop.recordFleetState(at: .testing(Date()), factory: metrics)
            #expect(zones.lastValue == 0)
        }
    }

    @Test("app shutdown cancels the agent maintenance heartbeat loop")
    func shutdownCancelsHeartbeat() async throws {
        let app = try await Application.makeForTesting()
        let service: AgentService

        do {
            try await configure(app)

            service = app.agentService

            _ = try await pollUntil { await service.maintenance.isHeartbeatActive ? true : nil }

        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()

        #expect(await !service.maintenance.isHeartbeatActive)
    }

    /// Cancellation alone is not enough: a tick that already woke from its sleep
    /// keeps sweeping the database after `cancel()`, and if the application tears
    /// down underneath it, `app.db` faults with "Core not configured" (the CI
    /// crash in `checkStaleAgents`). `shutdown()` must therefore *await* the
    /// loop's exit. A millisecond interval keeps a tick in flight essentially
    /// always, so shutting down here races the loop body rather than the sleep —
    /// without the await, this test crashes the process at teardown.
    @Test("shutdown waits for an in-flight heartbeat tick before app teardown")
    func shutdownAwaitsInFlightTick() async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let service = AgentService(app: app, heartbeatInterval: .milliseconds(1))

            // Let the startup task arm the loop and run a few ticks so shutdown
            // lands mid-tick, not before the first one.
            _ = try await pollUntil { await service.maintenance.isHeartbeatActive ? true : nil }
            try await Task.sleep(for: .milliseconds(50))

            // Must not return until the loop has fully exited.
            await service.shutdown()
            #expect(await !service.maintenance.isHeartbeatActive)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        // If shutdown() returned with the tick still running, this teardown
        // clears app storage under it and the process fatal-errors.
        try await app.shutdownForTesting()
    }

    /// The lifecycle handler only shuts down the service instance that exists
    /// at shutdown time. `Application.agentService` is a lazy getter, so a
    /// stray late caller — a detached request/socket task running after
    /// `asyncShutdown` cleared storage — creates a *fresh* service on the dead
    /// app that nothing will ever shut down. Its heartbeat must refuse to arm:
    /// an armed tick touching `app.db` after core teardown is the recurring
    /// "Core not configured" CI crash.
    @Test("a service created after app shutdown never arms its heartbeat")
    func postShutdownServiceStaysDisarmed() async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()

        // Simulate the stray late caller. A millisecond interval means an
        // armed loop would tick (and crash the process) within the wait below.
        let resurrected = AgentService(app: app, heartbeatInterval: .milliseconds(1))

        // Give the init's arming task ample time to run; the guard must have
        // kept the loop disarmed.
        try await Task.sleep(for: .milliseconds(200))
        #expect(await !resurrected.maintenance.isHeartbeatActive)
    }
}
