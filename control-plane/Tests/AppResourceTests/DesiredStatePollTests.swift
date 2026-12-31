import Fluent
import Foundation
import NIOCore
import SQLKit
import StratoShared
import Synchronization
import Testing
import Vapor

import AppTestSupport
@testable import App

/// End-to-end tests for the desired-state long-poll (STR-146), the transport
/// that replaces pushed `desired_state` frames.
///
/// Like the image-download mTLS suite these bind a real HTTP server on an
/// ephemeral loopback port: the XFCC provenance check only accepts the header
/// from a loopback peer, and Vapor's in-memory `test()` harness has no remote
/// address at all, so neither the accept nor the reject path can be reached
/// through it.
@Suite("Desired-state long-poll", .serialized, .postgresFixture)
struct DesiredStatePollTests {

    private static let path = "/agent/desired-state"

    /// Enable SPIRE mTLS auth without a trust bundle, so the XFCC `URI=` alone
    /// establishes identity (relying on Envoy's own verification) — the same
    /// setup the image-download suite uses.
    private func enableSPIRE(on app: Application) {
        app.spireService = SPIREService(
            config: SPIREServiceConfig(enabled: true, trustDomain: "strato.local"),
            logger: app.logger,
            httpClient: app.client)
    }

    private func xfccHeader(identity: String) -> (name: String, value: String) {
        ("X-Forwarded-Client-Cert", "URI=spiffe://strato.local/\(identity)")
    }

    private func registerAgentRow(
        app: Application,
        name: String,
        siteID: UUID? = nil,
        organizationID: UUID? = nil
    ) async throws -> Agent {
        let builder = TestDataBuilder(db: app.db)
        // Agents are organization-scoped, and most of these tests register
        // theirs before creating any org — the transport under test doesn't
        // care which org the agent lives in, so make sure one exists.
        let scopeID: UUID
        if let organizationID {
            scopeID = organizationID
        } else if let existing = try await Organization.query(on: app.db)
            .sort(\.$createdAt).first()
        {
            scopeID = try existing.requireID()
        } else {
            scopeID = try await builder.createOrganization(name: "Poll Fixture Org").requireID()
        }
        let agent = try await builder.createAgent(
            named: name,
            hostname: "\(name).test",
            resources: AgentResources(
                totalCPU: 8, availableCPU: 8,
                totalMemory: 1 << 33, availableMemory: 1 << 33,
                totalDisk: 1 << 40, availableDisk: 1 << 40),
            siteID: siteID,
            organizationScope: .organization(scopeID))
        let sessionID = UUID()
        let sql = try #require(app.db as? any SQLDatabase)
        try await sql.raw(
            "UPDATE agents SET inventory_session_id = \(bind: sessionID) WHERE id = \(bind: agent.requireID())"
        ).run()
        try await AgentProtocolSession.persist(
            AgentProtocolCompatibility.localOffer, agentID: agent.requireID(), sessionID: sessionID, on: app.db)
        return agent
    }

    private func poll(
        app: Application, port: Int, identity: String = "agent/poll-agent", ifNoneMatch: String? = nil,
        inventorySessionID: UUID? = nil, timeout: TimeAmount? = nil
    ) async throws -> ClientResponse {
        let header = xfccHeader(identity: identity)
        let row = try await Agent.query(on: app.db).filter(\.$name == String(identity.split(separator: "/").last ?? ""))
            .first()
        let persisted: UUID?
        if let row {
            persisted = try await AgentProtocolSession.load(agentID: row.requireID(), on: app.db).id
        } else {
            persisted = nil
        }
        let sessionID = inventorySessionID ?? persisted ?? UUID()
        return try await app.client.get(URI(string: "http://127.0.0.1:\(port)\(Self.path)")) { req in
            req.headers.add(name: header.name, value: header.value)
            req.headers.add(name: AgentProtocolCompatibility.sessionHeader, value: sessionID.uuidString)
            req.headers.add(
                name: AgentUpdateBridgeResponse.wireVersionHeader, value: String(Int(AgentProtocolCompatibility.major)))
            if let ifNoneMatch {
                req.headers.add(name: "If-None-Match", value: ifNoneMatch)
            }
            req.timeout = timeout
        }
    }

    private func decodeSync(_ response: ClientResponse) throws -> DesiredStateMessage {
        let body = try #require(response.body)
        #expect(response.headers.first(name: .contentType) == "application/protobuf")
        let envelope = try WireProtocol.decodeEnvelope(Data(body.readableBytesView))
        #expect(envelope.type == .desiredState)
        return try envelope.decode(as: DesiredStateMessage.self)
    }

    @Test("Wire-skewed bridge receives only its staged artifact and cannot fetch workloads")
    func bridgeSkew() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            let agent = try await self.registerAgentRow(app: app, name: "poll-agent")
            agent.version = "old"
            agent.updateDesiredVersion = "new"
            agent.updateArtifactOverride = ResolvedAgentArtifact(
                url: "https://example.test/agent", sha256: String(repeating: "ab", count: 32),
                kind: .binary, tarballMember: "")
            try await agent.save(on: app.db)
            let skew = String(Int(AgentProtocolCompatibility.major) + 1)
            let headers: HTTPHeaders = [
                "X-Forwarded-Client-Cert": "URI=spiffe://strato.local/agent/poll-agent",
                AgentUpdateBridgeResponse.wireVersionHeader: skew,
            ]
            let bridge = try await app.client.get(
                URI(string: "http://127.0.0.1:\(port)" + AgentUpdateBridgeResponse.path), headers: headers)
            #expect(bridge.status == .ok)
            let body = try #require(bridge.body)
            let response = try JSONDecoder().decode(AgentUpdateBridgeResponse.self, from: Data(body.readableBytesView))
            #expect(response.update?.targetVersion == "new")
            #expect(response.update?.sha256 == String(repeating: "ab", count: 32))
            let refused = try await app.client.get(
                URI(string: "http://127.0.0.1:\(port)" + Self.path), headers: headers)
            #expect(refused.status == .conflict)
            agent.administrativelyOffline = true
            try await agent.save(on: app.db)
            let revoked = try await app.client.get(
                URI(string: "http://127.0.0.1:\(port)" + AgentUpdateBridgeResponse.path), headers: headers)
            #expect(revoked.status == .forbidden)
            let anonymous = try await app.client.get(
                URI(string: "http://127.0.0.1:\(port)" + AgentUpdateBridgeResponse.path))
            #expect(anonymous.status == .unauthorized)
        }
    }

    @Test("Polls without a negotiated session are rejected while the update bridge stays independent")
    func matchingLegacyAndUnassignedBridge() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            _ = try await self.registerAgentRow(app: app, name: "poll-agent")
            let headers: HTTPHeaders = ["X-Forwarded-Client-Cert": "URI=spiffe://strato.local/agent/poll-agent"]
            let ordinary = try await app.client.get(
                URI(string: "http://127.0.0.1:\(port)" + Self.path), headers: headers)
            #expect(ordinary.status == .conflict)
            let bridge = try await app.client.get(
                URI(string: "http://127.0.0.1:\(port)" + AgentUpdateBridgeResponse.path), headers: headers)
            let body = try #require(bridge.body)
            let response = try JSONDecoder().decode(AgentUpdateBridgeResponse.self, from: Data(body.readableBytesView))
            #expect(response.update == nil)
            #expect(response.workloadWireVersion == Int(AgentProtocolCompatibility.major))
            let keys = try #require(
                try JSONSerialization.jsonObject(with: Data(body.readableBytesView)) as? [String: Any])
            #expect(Set(keys.keys) == ["exchangeVersion", "workloadWireVersion"])
        }
    }

    @Test("A parked poll cannot serve a superseded registration session")
    func parkedPollRejectsSupersededSession() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            let agent = try await self.registerAgentRow(app: app, name: "poll-agent")
            app.desiredStatePollHoldWindow = .seconds(30)
            let session = try await AgentProtocolSession.load(agentID: agent.requireID(), on: app.db)
            let first = try await self.poll(app: app, port: port)
            let etag = try #require(first.headers.first(name: .eTag))
            let parked = Task {
                try await self.poll(app: app, port: port, ifNoneMatch: etag, inventorySessionID: session.id)
            }
            var isParked = false
            for _ in 0..<200 {
                isParked = await app.desiredStatePollRegistry.parkedAgentKeys
                    .contains("spiffe://strato.local/agent/poll-agent")
                if isParked { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(isParked)
            let replacement = UUID()
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw(
                "UPDATE agents SET inventory_session_id = \(bind: replacement) WHERE id = \(bind: agent.requireID())"
            ).run()
            try await AgentProtocolSession.persist(
                AgentProtocolCompatibility.localOffer, agentID: agent.requireID(),
                sessionID: replacement, on: app.db)
            await app.desiredStatePollRegistry.ring(agentKey: "spiffe://strato.local/agent/poll-agent")
            #expect(try await parked.value.status == .conflict)
            let stale = try await self.poll(app: app, port: port, inventorySessionID: session.id)
            #expect(stale.status == .conflict)
            let current = try await self.poll(app: app, port: port)
            #expect(current.status == .ok)
        }
    }

    // MARK: Payload

    /// The response is a full `MessageEnvelope`, not a bare payload, so both
    /// transports use the same routing and decoding path.
    @Test("An agent SVID identity is served its own desired state in an envelope")
    func servesDesiredState() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            let agent = try await self.registerAgentRow(app: app, name: "poll-agent")

            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Poll Org")
            let project = try await builder.createProject(
                name: "Poll Project", description: "poll tests", organization: org)
            let vm = try await builder.createVM(name: "poll-vm", project: project)
            vm.hypervisorId = agent.id!.uuidString
            try await vm.save(on: app.db)
            try await attachBootVolume(to: vm, on: agent.id!.uuidString, using: app.db)

            let response = try await self.poll(app: app, port: port)

            #expect(response.status == .ok)
            #expect(response.headers.first(name: .eTag) != nil)
            let sync = try self.decodeSync(response)
            #expect(sync.vms.values.map(\.vmID) == [vm.id!.uuidString])
        }
    }

    @Test("A preserved pre-guest-agent schema migrates before desired-state polling")
    func upgradesPreservedSchemaBeforePolling() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)

            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Upgrade Poll Org")
            let project = try await builder.createProject(
                name: "Upgrade Poll Project", description: "upgrade poll tests", organization: org)
            let user = try await builder.createUser(
                username: "upgrade-poll-user",
                email: "upgrade-poll@example.com")
            let site = try await builder.placementSite(for: project)
            let agent = try await self.registerAgentRow(
                app: app,
                name: "poll-agent",
                siteID: try site.requireID(),
                organizationID: try org.requireID())
            let vm = try await builder.createVM(name: "upgrade-poll-vm", project: project)
            vm.hypervisorId = agent.id!.uuidString
            try await vm.save(on: app.db)
            let boot = try await builder.createVolume(
                name: "upgrade-poll-boot", project: project, createdBy: user)
            boot.$vm.id = vm.id
            boot.volumeType = .boot
            boot.deviceName = VolumeDeviceName.disk(0).rawValue
            boot.bootOrder = 0
            try await boot.save(on: app.db)

            // Recreate a preserved database from the release immediately before
            // guest_agent_enabled: the baseline is already recorded and contains
            // live VM rows, but this incremental migration has not run yet.
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("ALTER TABLE vms DROP COLUMN guest_agent_enabled").run()
            try await MigrationLog.query(on: app.db)
                .filter(\.$name == AddGuestAgentEnabledToVM().name)
                .delete()

            try await SchemaMigrator.run(on: app, options: .init())

            let response = try await self.poll(app: app, port: port)
            #expect(response.status == .ok)
            let sync = try self.decodeSync(response)
            #expect(sync.vms.values.map(\.vmID) == [vm.id!.uuidString])
            #expect(sync.vms.values.first?.spec.guestAgentEnabled == false)
        }
    }

    @Test("A poll for an agent with no workloads is served an empty sync, not an error")
    func servesEmptySync() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            _ = try await self.registerAgentRow(app: app, name: "poll-agent")

            let response = try await self.poll(app: app, port: port)

            #expect(response.status == .ok)
            #expect(try self.decodeSync(response).vms.values.isEmpty)
        }
    }

    @Test("A poison VM is omitted from a 200 response instead of failing the host poll")
    func poisonVMStillReturns200() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            let builder = TestDataBuilder(db: app.db)
            _ = try await builder.createUser(
                username: "poison-poll-owner", email: "poison-poll-owner@example.com")
            let org = try await builder.createOrganization(name: "Poison Poll Org")
            let project = try await builder.createProject(
                name: "Poison Poll Project", description: "poll isolation", organization: org)
            let site = try await builder.placementSite(for: project)
            let agent = try await self.registerAgentRow(
                app: app, name: "poll-agent", siteID: try site.requireID(),
                organizationID: try org.requireID())
            let poison = try await builder.createVM(name: "poison-poll-vm", project: project)
            poison.hypervisorId = try agent.requireID().uuidString
            try await poison.save(on: app.db)

            let response = try await self.poll(app: app, port: port)

            #expect(response.status == .ok)
            #expect(try self.decodeSync(response).vms.values.isEmpty)
            let reloaded = try #require(try await VM.find(poison.id, on: app.db))
            #expect(reloaded.conditions.degraded?.reason.contains("cannot be assembled") == true)
        }
    }

    @Test("Hold jitter uses the injected source and retains the production ceiling")
    func boundedHoldJitter() async throws {
        try await withTestApp { app in
            app.desiredStatePollHoldWindow = .seconds(60)
            let samples = Mutex<[Double]>([0, 0.5, 1, -1, 2, .nan])
            app.desiredStatePollRandomUnit = { samples.withLock { $0.removeFirst() } }
            let windows = (0..<6).map { _ in app.nextDesiredStatePollHoldWindow() }
            #expect(
                windows == [
                    .seconds(36), .milliseconds(40_500), .seconds(45),
                    .seconds(36), .seconds(45), .seconds(45),
                ])
            #expect(samples.withLock { $0.isEmpty })
            app.desiredStatePollHoldWindow = .milliseconds(200)
            app.desiredStatePollRandomUnit = { 0 }
            #expect(app.nextDesiredStatePollHoldWindow() == .milliseconds(160))
            app.desiredStatePollHoldWindow = .seconds(-1)
            #expect(app.nextDesiredStatePollHoldWindow() == .zero)
        }
    }

    // MARK: Conditional requests

    @Test("A matching If-None-Match parks and answers 304 with the same ETag", arguments: [0.0, 1.0])
    func matchingValidatorParksThen304(unit: Double) async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            _ = try await self.registerAgentRow(app: app, name: "poll-agent")
            app.desiredStatePollHoldWindow = .milliseconds(200)
            let samples = Mutex(0)
            app.desiredStatePollRandomUnit = {
                samples.withLock { $0 += 1 }; return unit
            }

            let first = try await self.poll(app: app, port: port)
            let etag = try #require(first.headers.first(name: .eTag))

            let started = ContinuousClock().now
            let second = try await self.poll(app: app, port: port, ifNoneMatch: etag)
            let elapsed = ContinuousClock().now - started

            #expect(second.status == .notModified)
            #expect(second.headers.first(name: .eTag) == etag)
            // It parked rather than answering immediately, which is the whole
            // point: an instant 304 would make the agent spin.
            #expect(elapsed >= .milliseconds(unit == 0 ? 110 : 150))
            #expect(samples.withLock { $0 } == 2)
        }
    }

    /// The correctness invariant of the whole design (ADR 0001: the version is
    /// "a bandwidth saving", never a gate on *whether* the agent fetches). A
    /// request with no validator must always be answered with a full payload,
    /// however unchanged the state is — otherwise a wrong ETag anywhere would
    /// strand the agent with no way back.
    @Test("A request with no validator is always served a full payload")
    func unconditionalRequestAlwaysServed() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            _ = try await self.registerAgentRow(app: app, name: "poll-agent")
            // Deliberately long: the "did not park" assertion below is then a
            // gap of seconds rather than a race against how long one assembly
            // takes on a loaded test machine.
            app.desiredStatePollHoldWindow = .seconds(10)

            let first = try await self.poll(app: app, port: port)
            #expect(first.status == .ok)

            // Nothing changed in between, and a conditional poll would 304 here.
            let started = ContinuousClock().now
            let second = try await self.poll(app: app, port: port)
            let elapsed = ContinuousClock().now - started

            #expect(second.status == .ok)
            #expect(second.headers.first(name: .eTag) == first.headers.first(name: .eTag))
            // And it did not park on the way: an unconditional fetch has
            // nothing to wait for.
            #expect(elapsed < .seconds(5))
        }
    }

    @Test("A stale If-None-Match is served immediately rather than parked")
    func staleValidatorServedImmediately() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            _ = try await self.registerAgentRow(app: app, name: "poll-agent")
            app.desiredStatePollHoldWindow = .seconds(30)

            let response = try await self.poll(
                app: app, port: port, ifNoneMatch: "\"not-the-current-digest\"")

            #expect(response.status == .ok)
        }
    }

    // MARK: Doorbell

    /// The doorbell's whole job: a parked poll answers as soon as the state it
    /// is waiting on actually changes, rather than sitting out its hold window.
    @Test("A doorbell wakes a parked poll with the changed payload")
    func doorbellWakesParkedPoll() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            let agent = try await self.registerAgentRow(app: app, name: "poll-agent")
            // Long enough that a 200 inside it can only have come from the
            // doorbell, not from the window expiring.
            app.desiredStatePollHoldWindow = .seconds(30)

            let first = try await self.poll(app: app, port: port)
            let etag = try #require(first.headers.first(name: .eTag))

            let parked = Task { try await self.poll(app: app, port: port, ifNoneMatch: etag) }

            // Wait for the poll to actually be parked before changing anything,
            // so this tests the wake-up and not a lucky race with assembly.
            var isParked = false
            for _ in 0..<200 {
                isParked = await app.desiredStatePollRegistry.parkedAgentKeys
                    .contains("spiffe://strato.local/agent/poll-agent")
                if isParked { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(isParked)

            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Doorbell Org")
            let project = try await builder.createProject(
                name: "Doorbell Project", description: "doorbell tests", organization: org)
            let vm = try await builder.createVM(name: "doorbell-vm", project: project)
            vm.hypervisorId = agent.id!.uuidString
            try await vm.save(on: app.db)
            try await attachBootVolume(to: vm, on: agent.id!.uuidString, using: app.db)

            await app.agentService.syncDesiredState(agentId: agent.id!.uuidString)

            let woken = try await parked.value
            #expect(woken.status == .ok)
            #expect(woken.headers.first(name: .eTag) != etag)
            #expect(try self.decodeSync(woken).vms.values.map(\.vmID) == [vm.id!.uuidString])
        }
    }

    /// The assembly has read the host's VMs and is still reading other tables
    /// when one of them changes and the doorbell rings for it. No poll is parked yet to hear it (#2292).
    @Test("A doorbell that is delivered during an assembly isn't lost")
    func doorbellDuringAssembly() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            let agent = try await self.registerAgentRow(app: app, name: "poll-agent")
            app.desiredStatePollHoldWindow = .seconds(30)

            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Gap Org")
            let project = try await builder.createProject(
                name: "Gap Project", description: "poll tests", organization: org)
            let vm = try await builder.createVM(name: "gap-vm", project: project)
            vm.hypervisorId = agent.id!.uuidString
            try await vm.save(on: app.db)
            try await attachBootVolume(to: vm, on: agent.id!.uuidString, using: app.db)

            let first = try await self.poll(app: app, port: port)
            let etag = try #require(first.headers.first(name: .eTag))

            let sql = try #require(app.db as? any SQLDatabase)
            let started = ContinuousClock.now
            let pending = try await app.db.transaction { tx in
                let lock = try #require(tx as? any SQLDatabase)
                try await lock.raw("LOCK TABLE sandboxes IN ACCESS EXCLUSIVE MODE").run()
                let pending = Task { try await self.poll(app: app, port: port, ifNoneMatch: etag) }
                var isWaiting = false
                while !isWaiting, ContinuousClock.now < started + .seconds(20) {
                    try await Task.sleep(for: .milliseconds(5))
                    isWaiting =
                        try await sql.raw(
                            "SELECT 1 FROM pg_locks WHERE NOT granted AND relation = 'sandboxes'::regclass"
                        ).first() != nil
                }
                #expect(isWaiting)

                vm.generation += 1
                try await vm.save(on: app.db)
                let registry = app.desiredStatePollRegistry
                let before = await registry.deliveryCount
                await registry.ring(agentKey: "spiffe://strato.local/agent/poll-agent")
                while await registry.deliveryCount == before { try await Task.sleep(for: .milliseconds(5)) }
                #expect(await registry.parkedAgentKeys.isEmpty)
                return pending
            }

            let response = try await pending.value
            #expect(response.status == .ok)
            #expect(started.duration(to: .now) < .seconds(20))
            #expect(try self.decodeSync(response).vms.values.map(\.generation) == [vm.generation])
        }
    }

    @Test("Only a delivery to this agent, or to all, keeps it from parking")
    func onlyOwnDeliveriesSkipParking() async {
        let registry = DesiredStatePollRegistry()
        func deliver(_ ring: () async -> Void) async {
            let before = await registry.deliveryCount
            await ring()
            while await registry.deliveryCount == before { await Task.yield() }
        }
        /// Whether a wait for agent "a" that knows of `count` deliveries parks.
        func parks(after count: UInt64) async -> Bool {
            let deadline = ContinuousClock.now + .milliseconds(200)
            await registry.wait(agentKey: "a", until: deadline, after: count)
            return ContinuousClock.now >= deadline
        }

        await deliver { await registry.ring(agentKey: "a") }
        let count = await registry.deliveryCount
        #expect(await parks(after: count))
        await deliver { await registry.ring(agentKey: "b") }
        #expect(await parks(after: count))
        await deliver { await registry.ringAll() }
        #expect(await !parks(after: count))
        let next = await registry.deliveryCount
        await deliver { await registry.ring(agentKey: "a") }
        #expect(await !parks(after: next))
        #expect(await parks(after: await registry.deliveryCount))
    }

    /// An idle poll is the fleet's steady state, so it must cost one assembly,
    /// not two. A change nobody rang for is therefore not noticed by the poll
    /// that was already parked; it costs one round trip, because the agent's
    /// next poll assembles before it parks.
    @Test("A poll whose hold window expires answers from the assembly it already made")
    func expiredWindowDoesNotAssembleAgain() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            let agent = try await self.registerAgentRow(app: app, name: "poll-agent")
            app.desiredStatePollHoldWindow = .seconds(2)
            app.desiredStatePollRandomUnit = { 1.0 }

            let first = try await self.poll(app: app, port: port)
            let etag = try #require(first.headers.first(name: .eTag))

            let parked = Task { try await self.poll(app: app, port: port, ifNoneMatch: etag) }
            var isParked = false
            for _ in 0..<200 {
                isParked = await app.desiredStatePollRegistry.parkedAgentKeys
                    .contains("spiffe://strato.local/agent/poll-agent")
                if isParked { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(isParked)

            // Placed without a doorbell, as a missed ring would leave it.
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Silent Org")
            let project = try await builder.createProject(
                name: "Silent Project", description: "poll tests", organization: org)
            let vm = try await builder.createVM(name: "silent-vm", project: project)
            vm.hypervisorId = agent.id!.uuidString
            try await vm.save(on: app.db)
            try await attachBootVolume(to: vm, on: agent.id!.uuidString, using: app.db)

            let expired = try await parked.value
            #expect(expired.status == .notModified)
            #expect(expired.headers.first(name: .eTag) == etag)

            let next = try await self.poll(app: app, port: port, ifNoneMatch: etag)
            #expect(next.status == .ok)
            #expect(try self.decodeSync(next).vms.values.map(\.vmID) == [vm.id!.uuidString])
        }
    }

    // MARK: Authentication and scoping

    @Test("A request with no client certificate is unauthorized")
    func noCertificateIsUnauthorized() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            _ = try await self.registerAgentRow(app: app, name: "poll-agent")

            let response = try await app.client.get(URI(string: "http://127.0.0.1:\(port)\(Self.path)"))

            #expect(response.status == .unauthorized)
        }
    }

    @Test("A non-agent SPIFFE identity is refused")
    func nonAgentIdentityRefused() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            _ = try await self.registerAgentRow(app: app, name: "poll-agent")

            let response = try await self.poll(app: app, port: port, identity: "control-plane")

            #expect(response.status == .forbidden)
        }
    }

    @Test("An agent identity with no registered agent row is refused")
    func unregisteredAgentRefused() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)

            // A valid SVID for a node that enrolled but never registered: there
            // is no row to scope desired state to, so there is nothing to serve.
            let response = try await self.poll(app: app, port: port, identity: "agent/never-registered")

            #expect(response.status == .forbidden)
        }
    }

    @Test("A client certificate is refused when SPIRE is not configured")
    func withoutSPIRERefused() async throws {
        try await withRunningPollApp { app, port in
            // No enableSPIRE: nothing an agent presents can authenticate here,
            // so this is operator misconfiguration rather than a 403.
            _ = try await self.registerAgentRow(app: app, name: "poll-agent")

            let response = try await self.poll(app: app, port: port)

            #expect(response.status == .serviceUnavailable)
        }
    }

    /// The route has to be classified or it is rejected at boot; classifying it
    /// as anything but public would put the session-authorization middleware in
    /// front of a caller that has no session.
    @Test("The poll path is a public route class")
    func pollPathIsPublic() {
        #expect(AuthorizationMiddleware.classify(path: Self.path) == .isPublic)
    }

    // MARK: Assembly-cost guards (PR #985 review)

    /// A refused park must idle, not answer. The agent treats `304` as
    /// "re-poll now", so answering immediately would turn the excess polls of a
    /// looping agent into a hot loop against an endpoint that is deliberately
    /// exempt from rate limiting.
    @Test("Polls past the per-agent park cap idle out the window rather than answering early")
    func parkCapIdlesRatherThanAnswering() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            _ = try await self.registerAgentRow(app: app, name: "poll-agent")
            app.desiredStatePollHoldWindow = .milliseconds(600)

            let first = try await self.poll(app: app, port: port)
            let etag = try #require(first.headers.first(name: .eTag))

            // One more than the cap, all conditional so they all try to park.
            let count = DesiredStatePollRegistry.maxParkedPollsPerAgent + 1
            let started = ContinuousClock().now
            let responses = try await withThrowingTaskGroup(of: ClientResponse.self) { group in
                for _ in 0..<count {
                    group.addTask { try await self.poll(app: app, port: port, ifNoneMatch: etag) }
                }
                var all: [ClientResponse] = []
                for try await response in group { all.append(response) }
                return all
            }
            let elapsed = ContinuousClock().now - started

            #expect(responses.count == count)
            #expect(responses.allSatisfy { $0.status == .notModified })
            // Including the refused one: nothing came back early.
            #expect(elapsed >= .milliseconds(500))
        }
    }

    /// The server must be gone before the databases close: a request that is
    /// still served then ends the process (#2294).
    @Test("Shutdown answers parked and refused polls, then serves nobody")
    func shutdownAnswersPolls() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            _ = try await self.registerAgentRow(app: app, name: "poll-agent")
            app.desiredStatePollHoldWindow = .seconds(60)

            let first = try await self.poll(app: app, port: port)
            let etag = try #require(first.headers.first(name: .eTag))

            // One more than the cap, so that one of them idles instead of parking.
            let count = DesiredStatePollRegistry.maxParkedPollsPerAgent + 1
            let started = ContinuousClock.now
            try await withThrowingTaskGroup(of: ClientResponse.self) { group in
                for _ in 0..<count {
                    group.addTask { try await self.poll(app: app, port: port, ifNoneMatch: etag) }
                }
                for _ in 0..<400 where await app.desiredStatePollRegistry.parkedCount < count {
                    try await Task.sleep(for: .milliseconds(25))
                }
                #expect(await app.desiredStatePollRegistry.parkedCount == count)

                await ConnectionsLifecycle().shutdownAsync(app)

                for try await response in group {
                    #expect(response.status == .notModified)
                    #expect(response.headers.first(name: .eTag) == etag)
                }
            }
            #expect(ContinuousClock.now - started < .seconds(30))
            await #expect(throws: (any Error).self) { try await self.poll(app: app, port: port) }
        }
    }

    /// The server forgets a request when its connection closes, but the request
    /// goes on and still uses the database (#2294).
    @Test("Shutdown waits for a request whose client has hung up")
    func shutdownWaitsForAbandonedRequest() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            _ = try await self.registerAgentRow(app: app, name: "poll-agent")

            let shutdown = try await app.db.transaction { tx in
                let lock = try #require(tx as? any SQLDatabase)
                try await lock.raw("LOCK TABLE sandboxes IN ACCESS EXCLUSIVE MODE").run()
                await #expect(throws: (any Error).self) {
                    try await self.poll(app: app, port: port, timeout: .seconds(1))
                }
                #expect(app.runningRequests.count == 1)

                let shutdown = Task {
                    await ConnectionsLifecycle().shutdownAsync(app)
                    return app.runningRequests.count
                }
                try await Task.sleep(for: .milliseconds(300))
                #expect(app.runningRequests.count == 1)
                return shutdown
            }
            #expect(await shutdown.value == 0)
        }
    }

    /// Rings arriving inside the coalescing window collapse into one wake-up,
    /// and the single assembly that follows sees all of them — so a burst
    /// costs one assembly, not one per ring.
    @Test("A burst of doorbells wakes a parked poll once, with the latest state")
    func burstOfDoorbellsCoalesces() async throws {
        try await withRunningPollApp { app, port in
            self.enableSPIRE(on: app)
            let agent = try await self.registerAgentRow(app: app, name: "poll-agent")
            app.desiredStatePollHoldWindow = .seconds(30)

            let first = try await self.poll(app: app, port: port)
            let etag = try #require(first.headers.first(name: .eTag))

            let parked = Task { try await self.poll(app: app, port: port, ifNoneMatch: etag) }
            var isParked = false
            for _ in 0..<200 {
                isParked = await app.desiredStatePollRegistry.parkedAgentKeys
                    .contains("spiffe://strato.local/agent/poll-agent")
                if isParked { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(isParked)

            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Burst Org")
            let project = try await builder.createProject(
                name: "Burst Project", description: "burst tests", organization: org)
            let vm = try await builder.createVM(name: "burst-vm", project: project)
            vm.hypervisorId = agent.id!.uuidString
            try await vm.save(on: app.db)
            try await attachBootVolume(to: vm, on: agent.id!.uuidString, using: app.db)

            // Twenty rings back to back, well inside the coalescing window.
            for _ in 0..<20 {
                await app.desiredStatePollRegistry.ring(
                    agentKey: "spiffe://strato.local/agent/poll-agent")
            }

            let woken = try await parked.value
            #expect(woken.status == .ok)
            #expect(try self.decodeSync(woken).vms.values.map(\.vmID) == [vm.id!.uuidString])
        }
    }
}

// MARK: - Running-server harness

/// A real bound HTTP server, needed for the XFCC provenance check (which
/// demands a loopback remote address).
private func withRunningPollApp(_ test: (Application, Int) async throws -> Void) async throws {
    try await withTestApp { app in
        app.desiredStatePollRandomUnit = { 1 }
        try await app.server.start(address: .hostname("127.0.0.1", port: 0))

        // `defer` cannot hold an `await`, so the outcome is captured and
        // rethrown after the one shutdown every path runs through — leaving the
        // server up would invite the ServeCommand deinit race.
        let outcome: Result<Void, any Error>
        do {
            let port = try #require(
                app.http.server.shared.localAddress?.port, "HTTP server did not report a bound port")
            try await test(app, port)
            outcome = .success(())
        } catch {
            outcome = .failure(error)
        }
        await app.server.shutdown()
        try outcome.get()
    }
}
