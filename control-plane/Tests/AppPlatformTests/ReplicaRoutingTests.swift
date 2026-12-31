import Foundation
import SQLKit
import Testing
import Vapor
import StratoShared
import AppTestSupport
@testable import App

/// Collects pub/sub deliveries for assertions.
private actor MessageCollector {
    private(set) var messages: [String] = []
    func append(_ message: String) { messages.append(message) }

    /// Poll until at least `count` messages arrived or the timeout elapses.
    func waitFor(count: Int, timeoutMilliseconds: Int = 2000) async -> [String] {
        for _ in 0..<(timeoutMilliseconds / 20) {
            if messages.count >= count { return messages }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return messages
    }
}

/// Store-level tests for pub/sub and doorbell payloads.
@Suite("Replica Routing Primitive Tests", .postgresFixture)
struct ReplicaRoutingPrimitiveTests {

    private func makeService() -> (CoordinationService, InMemoryCoordinationStore) {
        let store = InMemoryCoordinationStore()
        return (CoordinationService(store: store, logger: Logger(label: "routing-test")), store)
    }

    @Test("Published messages reach every subscriber of the channel")
    func publishSubscribe() async {
        let (_, store) = makeService()
        let collectorA = MessageCollector()
        let collectorB = MessageCollector()
        let other = MessageCollector()

        await store.subscribe(channel: "chan-1") { message in
            Task { await collectorA.append(message) }
        }
        await store.subscribe(channel: "chan-1") { message in
            Task { await collectorB.append(message) }
        }
        await store.subscribe(channel: "chan-2") { message in
            Task { await other.append(message) }
        }

        await store.publish(channel: "chan-1", message: "hello")

        #expect(await collectorA.waitFor(count: 1) == ["hello"])
        #expect(await collectorB.waitFor(count: 1) == ["hello"])
        #expect(await other.waitFor(count: 1, timeoutMilliseconds: 200).isEmpty)
    }

    @Test("Doorbells land on the one fleet-wide channel, tagged with the publisher")
    func doorbellPublish() async {
        let (service, store) = makeService()
        let collector = MessageCollector()

        await store.subscribe(channel: CoordinationService.doorbellChannel) { message in
            Task { await collector.append(message) }
        }

        await service.publishDoorbell(agentKey: agentKey("agent-a"), fromReplica: "replica-9")

        let received = await collector.waitFor(count: 1)
        #expect(received.count == 1)
        let parsed = received.first.flatMap(CoordinationService.parseDoorbell)
        #expect(parsed?.replicaId == "replica-9")
        #expect(parsed?.agentKey == agentKey("agent-a"))
    }

    /// A SPIFFE ID contains no `|`, so one separator is enough to split the
    /// payload — but a payload that arrives malformed must be recognizable as
    /// such rather than silently splitting somewhere arbitrary.
    @Test("Doorbell payloads round-trip and malformed ones parse to nil")
    func doorbellPayloadRoundTrip() {
        let payload = CoordinationService.doorbellPayload(
            agentKey: agentKey("agent-a"), fromReplica: "replica-9")
        let parsed = CoordinationService.parseDoorbell(payload)
        #expect(parsed?.replicaId == "replica-9")
        #expect(parsed?.agentKey == agentKey("agent-a"))

        #expect(CoordinationService.parseDoorbell("no-separator") == nil)
        #expect(CoordinationService.parseDoorbell("|agent") == nil)
        #expect(CoordinationService.parseDoorbell("replica|") == nil)
    }
}

/// AgentService-level doorbell tests (issue #261, STR-146): a mutation rings
/// the fleet-wide broadcast without consulting any directory, an offline agent
/// is rung anyway, and a socket close marks the agent offline.
@Suite("Replica Routing AgentService Tests", .serialized, .postgresFixture)
final class ReplicaRoutingAgentServiceTests {

    /// App harness with a shared coordination store injected before the
    /// AgentService exists, standing in for the store both "replicas" of a
    /// cluster would share.
    private func withApp(
        _ test: (Application, CoordinationService, InMemoryCoordinationStore) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let store = InMemoryCoordinationStore()
            let coordination = CoordinationService(store: store, logger: app.logger)
            app.coordination = coordination

            try await test(app, coordination, store)

        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    /// A project that the registered agents serve.
    private func project(in app: Application) async throws -> UUID {
        let organization = try await Organization.query(on: app.db).sort(\.$createdAt).first()
        return try await TestDataBuilder(db: app.db).createProject(
            name: "Routed", description: "Served by the agents", organization: organization
        ).requireID()
    }

    private func registerAgent(
        app: Application,
        named agentName: String = "routed-agent",
        protocolCapabilities: [String] = []
    ) async throws -> String {
        let orgID: UUID
        if let existing = try await Organization.query(on: app.db).sort(\.$createdAt).first() {
            orgID = try existing.requireID()
        } else {
            let org = Organization(name: "Routing Org", description: "org for routing tests")
            try await org.save(on: app.db)
            orgID = try org.requireID()
        }
        return try await TestDataBuilder(db: app.db).registerAgent(
            on: app, named: agentName, hostname: "test-host", protocolCapabilities: protocolCapabilities,
            organizationScope: .organization(orgID))
    }

    /// The point of the broadcast: a mutation publishes without consulting
    /// any routing key, so wherever the agent's poll or socket happens to live
    /// is not this replica's problem.
    @Test("A sync rings the broadcast doorbell regardless of where the agent is")
    func syncRingsBroadcastDoorbell() async throws {
        try await withApp { app, _, store in
            let agentId = try await self.registerAgent(app: app)

            // The agent's socket lives elsewhere — this test holds none — and
            // nothing here says where, which is the point.
            let collector = MessageCollector()
            await store.subscribe(channel: CoordinationService.doorbellChannel) { message in
                Task { await collector.append(message) }
            }

            await app.agentService.syncDesiredState(agentId: agentId)

            let received = await collector.waitFor(count: 1)
            #expect(
                received.compactMap { CoordinationService.parseDoorbell($0)?.agentKey }
                    == [agentKey("routed-agent")])
        }
    }

    /// An offline agent still gets a doorbell — over-ringing is free, and
    /// suppressing it would mean re-introducing the routing lookup the
    /// broadcast exists to remove. What matters is that nothing waits on it.
    @Test("A sync for an offline agent still rings, and nothing blocks on it")
    func syncForOfflineAgentStillRings() async throws {
        try await withApp { app, _, store in
            let agentId = try await self.registerAgent(app: app)

            let collector = MessageCollector()
            await store.subscribe(channel: CoordinationService.doorbellChannel) { message in
                Task { await collector.append(message) }
            }

            await app.agentService.syncDesiredState(agentId: agentId)

            let received = await collector.waitFor(count: 1)
            #expect(
                received.compactMap { CoordinationService.parseDoorbell($0)?.agentKey }
                    == [agentKey("routed-agent")])
        }
    }

    /// Fleet-wide mutations (security groups, networks, sites) have no single
    /// agent to name, so they ring the wildcard rather than enumerating the
    /// fleet from the database.
    @Test("A fleet sync rings the wildcard doorbell")
    func fleetSyncRingsWildcard() async throws {
        try await withApp { app, _, store in
            _ = try await self.registerAgent(app: app)

            let collector = MessageCollector()
            await store.subscribe(channel: CoordinationService.doorbellChannel) { message in
                Task { await collector.append(message) }
            }

            await app.agentService.syncDesiredStateToFleet()

            let received = await collector.waitFor(count: 1)
            #expect(
                received.compactMap { CoordinationService.parseDoorbell($0)?.agentKey }
                    == [CoordinationService.doorbellAllAgents])
        }
    }

    /// The session the agent's current connection registered.
    private func registeredSession(on app: Application) async throws -> UUID {
        try #require(await app.agentService.observedInventorySessions[agentKey("routed-agent")])
    }

    private func expectOnline(_ agentId: String, session: UUID, on app: Application) async throws {
        #expect(await app.agentService.getAgentInfo(agentId)?.status == .online)
        #expect(await app.agentService.observedInventorySessions[agentKey("routed-agent")] == session)
        let agentUUID = try #require(UUID(uuidString: agentId))
        #expect(try await InventorySessionFence.current(agentID: agentUUID, on: app.db) == session)
    }

    @Test("Socket close marks the agent offline")
    func closeMarksOffline() async throws {
        try await withApp { app, _, _ in
            let agentId = try await self.registerAgent(app: app)
            let session = try await self.registeredSession(on: app)

            await app.agentService.removeAgent(agentKey("routed-agent"), inventorySession: session)

            #expect(await app.agentService.getAgentInfo(agentId)?.status == .offline)
            #expect(await app.agentService.observedInventorySessions[agentKey("routed-agent")] == nil)
        }
    }

    /// Work that goes on after shutdown has given up would crash the process,
    /// because the application no longer has a database (#2294).
    @Test("The cleanup after a socket close stops where it is once shutdown gives up on it")
    func shutdownCutsCloseShort() async throws {
        try await withApp { app, _, _ in
            let agentId = try await self.registerAgent(app: app)
            let session = try await self.registeredSession(on: app)
            let key = agentKey("routed-agent")

            let cleanup = try await app.db.transaction { tx in
                let sql = try #require(tx as? any SQLDatabase)
                try await sql.raw("LOCK TABLE agents IN ACCESS EXCLUSIVE MODE").run()
                let cleanup = app.backgroundTasks.spawn {
                    await app.agentService.removeAgent(key, inventorySession: session)
                }
                while await app.agentService.observedInventorySessions[key] != nil {
                    try await Task.sleep(for: .milliseconds(5))
                }
                await app.backgroundTasks.drain(
                    timeout: .milliseconds(100), cancellationGrace: .milliseconds(100))
                return cleanup
            }
            await cleanup.value

            #expect(await app.agentService.getAgentInfo(agentId)?.status == .online)
            await #expect(throws: CancellationError.self) {
                try await app.agentService.beginObservedInventorySession(for: key)
            }
        }
    }

    @Test("A late socket close leaves an agent that already reconnected online")
    func lateCloseKeepsReconnectedAgentOnline() async throws {
        try await withApp { app, _, _ in
            let agentId = try await self.registerAgent(app: app)
            let closed = try await self.registeredSession(on: app)
            _ = try await self.registerAgent(app: app)
            let current = try await self.registeredSession(on: app)

            await app.agentService.removeAgent(agentKey("routed-agent"), inventorySession: closed)

            try await self.expectOnline(agentId, session: current, on: app)
        }
    }

    @Test("A late socket close leaves an agent that reconnected to another replica online")
    func lateCloseKeepsAgentOnAnotherReplicaOnline() async throws {
        try await withApp { app, _, _ in
            let agentId = try await self.registerAgent(app: app)
            let formerReplica = AgentService(app: app)
            let closed = UUID()
            try await formerReplica.beginObservedInventorySession(
                for: agentKey("routed-agent"), sessionID: closed)
            _ = try await self.registerAgent(app: app)
            let current = try await self.registeredSession(on: app)

            await formerReplica.removeAgent(agentKey("routed-agent"), inventorySession: closed)

            #expect(await formerReplica.observedInventorySessions[agentKey("routed-agent")] == nil)
            try await self.expectOnline(agentId, session: current, on: app)
            await formerReplica.shutdown()
        }
    }

    @Test("A socket that closes before it registers leaves the agent's status alone")
    func unregisteredCloseKeepsAgentOnline() async throws {
        try await withApp { app, _, _ in
            let agentId = try await self.registerAgent(app: app)
            let current = try await self.registeredSession(on: app)

            await app.agentService.removeAgent(agentKey("routed-agent"), inventorySession: UUID())

            try await self.expectOnline(agentId, session: current, on: app)
        }
    }

    @Test("Unregistering marks the agent offline, unless it already reconnected")
    func lateUnregisterKeepsReconnectedAgentOnline() async throws {
        try await withApp { app, coordination, _ in
            let agentId = try await self.registerAgent(app: app)
            let closed = try await self.registeredSession(on: app)
            _ = try await self.registerAgent(app: app)
            let current = try await self.registeredSession(on: app)

            try await app.agentService.unregisterAgent(
                agentId, fromAgentKey: agentKey("routed-agent"), inventorySession: closed)
            try await self.expectOnline(agentId, session: current, on: app)
            #expect(await coordination.isAgentPresent(agentKey: agentKey("routed-agent")) == true)

            try await app.agentService.unregisterAgent(
                agentId, fromAgentKey: agentKey("routed-agent"), inventorySession: current)
            #expect(await app.agentService.getAgentInfo(agentId)?.status == .offline)
            #expect(await coordination.isAgentPresent(agentKey: agentKey("routed-agent")) == false)
        }
    }

    @Test("Subscription probes round-trip through the doorbell channel")
    func subscriptionProbeRoundTrips() async throws {
        try await withApp { app, _, _ in
            // First call arms the subscriptions (idempotent) and publishes a
            // probe; delivery is asynchronous, so poll for the round trip.
            await app.replicaBridge.verifySubscriptions()

            var roundTripped = false
            for _ in 0..<100 {
                roundTripped = await app.replicaBridge.lastSubscriptionProbeRoundTripped
                if roundTripped { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(roundTripped)
        }
    }

    @Test("Schedulable agents are assembled from the shared registry")
    func schedulableAgentsFromDatabase() async throws {
        try await withApp { app, _, _ in
            let agentId = try await self.registerAgent(app: app)

            let schedulable = try await app.workloadPlacement.schedulableAgentsFromDatabase(
                serving: project(in: app))
            #expect(schedulable.count == 1)
            let entry = try #require(schedulable.first)
            #expect(entry.id == agentId)
            #expect(entry.name == "routed-agent")
            #expect(entry.availableCPU == 16)
            #expect(entry.runningVMCount == 0)
        }
    }

    @Test("Only an agent that offers the identity daemon capability is schedulable for it")
    func identityDaemonCapabilityReachesTheScheduler() async throws {
        try await withApp { app, _, _ in
            _ = try await self.registerAgent(app: app, named: "older")
            _ = try await self.registerAgent(
                app: app, named: "current", protocolCapabilities: [AgentProtocolCompatibility.vmGuestIdentity])
            let schedulable = try await app.workloadPlacement.schedulableAgentsFromDatabase(
                serving: project(in: app))
            #expect(schedulable.filter(\.supportsVMGuestIdentity).map(\.name) == ["current"])
            #expect(schedulable.count == 2)
        }
    }
}
