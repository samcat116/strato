import Fluent
import FluentSQL
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("Managed Ceph clusters", .serialized, .postgresFixture)
struct ManagedCephClusterTests {
    private static let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIP ceph"

    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let site: Site
        let project: Project
        let token: String
        let memberToken: String

        func path(_ suffix: String = "") throws -> String {
            "/api/sites/\(try site.requireID())/ceph-cluster\(suffix)"
        }

        func send(
            _ method: HTTPMethod, _ path: String, body: (any Content)? = nil, token: String? = nil
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? self.token)
                if let body { try req.content.encode(body) }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        func create(controller: UUID? = nil) async throws -> TestingHTTPResponse {
            try await send(
                .POST, path("/managed"), body: CreateManagedCephClusterRequest(storageControllerAgentId: controller))
        }

        func current() async throws -> CephClusterResponse {
            try await send(.GET, path()).content.decode(CephClusterResponse.self)
        }

        /// - Parameter problem: What the host lacks. Nil when it can run Ceph.
        func addAgent(
            _ name: String, problem: String? = nil,
            capabilities: [String] = [AgentProtocolCompatibility.cephCluster], reports: Bool = true
        ) async throws -> UUID {
            let observation = NodeDependencyObservation(
                id: .cephCluster, role: .storage, desiredState: .disabled, ownership: .observeOnly,
                supervisorState: .notApplicable, compatibility: .compatible, functionalState: .healthy,
                checkedAt: Date(), reason: problem.map { .init(code: .missingBinary, message: $0) },
                affectedCapabilities: [.cephClusterHost])
            let id = try await builder.registerAgent(
                on: app, named: name, protocolCapabilities: capabilities,
                dependencyObservations: reports ? [observation] : [], siteID: site.requireID())
            return try #require(UUID(uuidString: id))
        }

        func desired(_ agent: UUID) async throws -> DesiredCephCluster? {
            try await DesiredStateAssembler(app: app).assemble(agentId: agent.uuidString).optionalCephCluster
        }

        func report(_ ceph: ObservedCephCluster, from agent: UUID) async throws {
            let row = try #require(try await Agent.find(agent, on: app.db))
            var report = ObservedStateReport(
                agentId: agent.uuidString, vms: [], resources: row.resources)
            report.cephCluster = ceph
            await app.agentService.applyObservedStateReport(
                try MessageEnvelope(message: report), fromAgentKey: row.identity.key)
        }

        /// What the controller reports once the cluster runs.
        func created(_ desired: DesiredCephCluster, fsid: String? = nil) -> ObservedCephCluster {
            var status = ObservedCephStatus()
            status.health = .warning
            status.checks.values = [
                CephHealthCheck(code: "TOO_FEW_OSDS", severity: .warning, summary: "OSD count 0 < 3")
            ]
            (status.monCount, status.monQuorumCount) = (1, 1)
            (status.osdCount, status.osdUpCount, status.osdInCount) = (0, 0, 0)
            (status.capacityBytes, status.usedBytes) = (0, 0)
            return ObservedCephCluster(
                clusterId: desired.clusterID, observedGeneration: desired.generation, hostname: "host",
                address: "10.0.0.1", network: "10.0.0.0/24", orchestratorKey: ManagedCephClusterTests.key,
                controller: ObservedCephController(
                    fsid: fsid ?? desired.fsid, orchestratorKey: ManagedCephClusterTests.key,
                    monEndpoints: ["v2:10.0.0.1:3300"], status: status))
        }
    }

    private struct ErrorBody: Content { let reason: String }

    /// One connection, as in production, so that a request that needs a second one
    /// while it holds a transaction fails here too.
    private func withFixture(
        connections: Int = 1, _ test: (Fixture) async throws -> Void
    ) async throws {
        try await withTestApp(maxConnectionsPerEventLoop: connections) { app in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "ceph-admin", email: "ceph@example.com", isSystemAdmin: true)
            let member = try await builder.createUser(username: "ceph-member", email: "member@example.com")
            let organization = try await builder.createOrganization(name: "Ceph")
            try await builder.addUserToOrganization(user: member, organization: organization, role: "member")
            let project = try await builder.createProject(name: "A", description: "", organization: organization)
            let site = try await builder.createSite(
                name: "Ceph site", organizationScope: .organization(organization.requireID()))
            try await test(
                Fixture(
                    app: app, builder: builder, site: site, project: project,
                    token: try await admin.generateAPIKey(on: app.db),
                    memberToken: try await member.generateAPIKey(on: app.db)))
        }
    }

    // MARK: Creating

    @Test("One host creates the cluster, and the others let it in once its key is known")
    func lifecycle() async throws {
        try await withFixture { fixture in
            let agents = [
                try await fixture.addAgent("a"), try await fixture.addAgent("b"), try await fixture.addAgent("c"),
            ]
            for agent in agents { #expect(try await fixture.desired(agent) == nil) }

            let response = try await fixture.create()
            #expect(response.status == .accepted)
            let accepted = try response.content.decode(CephClusterResponse.self)
            #expect(accepted.managed)
            #expect(!accepted.hasCredential)
            #expect(accepted.monEndpoints.isEmpty)
            #expect(accepted.management?.conditions.converged == false)
            let controller = try #require(accepted.management?.storageController?.agentId)

            var controllers = 0
            for agent in agents {
                let desired = try #require(try await fixture.desired(agent))
                #expect(desired.fsid.lowercased() == accepted.fsid)
                #expect(desired.optionalOrchestratorKey == nil)
                guard desired.hasController else { continue }
                controllers += 1
                #expect(agent == controller)
                #expect(desired.controller.needsBootstrap)
                #expect(desired.controller.containerImage == ManagedCephCluster.defaultImage)
            }
            #expect(controllers == 1)

            let desired = try #require(try await fixture.desired(controller))
            try await fixture.report(fixture.created(desired), from: controller)
            let created = try await fixture.current()
            #expect(created.monEndpoints == ["v2:10.0.0.1:3300"])
            #expect(created.health == .warning)
            #expect(created.status?.checks.map(\.code) == ["TOO_FEW_OSDS"])
            #expect(created.management?.conditions.converged == true)
            #expect(created.management?.bootstrappedAt != nil)
            #expect(created.management?.notices.count == 1)
            #expect(created.management?.storageControllerIssue == nil)
            #expect(created.management?.hosts.filter(\.isAuthorized).map(\.agentId) == [controller])
            #expect(try await fixture.desired(controller)?.controller.needsBootstrap == false)

            let peer = try #require(agents.first { $0 != controller })
            let peerState = try #require(try await fixture.desired(peer))
            #expect(peerState.orchestratorKey == Self.key)
            try await fixture.report(
                ObservedCephCluster(
                    clusterId: peerState.clusterID, observedGeneration: 1, hostname: "peer",
                    orchestratorKey: Self.key), from: peer)
            #expect(try await fixture.current().management?.hosts.filter(\.isAuthorized).count == 2)
        }
    }

    @Test("The storage controller is a host that isn't the network controller, when there is a choice")
    func avoidsNetworkController() async throws {
        try await withFixture { fixture in
            let network = try await fixture.addAgent("a")
            let other = try await fixture.addAgent("b")
            let site = try #require(try await Site.find(fixture.site.requireID(), on: fixture.app.db))
            site.$networkControllerAgent.id = network
            try await site.save(on: fixture.app.db)
            let cluster = try await fixture.create().content.decode(CephClusterResponse.self)
            #expect(cluster.management?.storageController?.agentId == other)
        }
    }

    @Test("A site where no host can run Ceph says why for each of them")
    func noEligibleHost() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.create().content.decode(ErrorBody.self).reason.contains("has no agents"))
            let lacking = try await fixture.addAgent("lacking", problem: "cephadm is not installed")
            _ = try await fixture.addAgent("old", capabilities: [])
            _ = try await fixture.addAgent("silent", reports: false)
            let response = try await fixture.create()
            #expect(response.status == .conflict)
            let reason = try response.content.decode(ErrorBody.self).reason
            #expect(reason.contains("lacking isn't ready to run Ceph: cephadm is not installed"))
            #expect(reason.contains("old runs an agent that is too old"))
            #expect(reason.contains("silent hasn't reported yet"))
            #expect(try await fixture.create(controller: lacking).status == .conflict)
            #expect(try await fixture.create(controller: UUID()).status == .badRequest)
            #expect(try await CephCluster.query(on: fixture.app.db).count() == 0)
        }
    }

    @Test("A site has one cluster, and only people who manage the site change it")
    func oneClusterAndAuthorization() async throws {
        try await withFixture { fixture in
            let agent = try await fixture.addAgent("a")
            #expect(
                try await fixture.send(
                    .POST, fixture.path("/managed"), body: CreateManagedCephClusterRequest(),
                    token: fixture.memberToken
                ).status == .forbidden)
            #expect(try await fixture.create().status == .accepted)
            #expect(try await fixture.create().status == .conflict)
            #expect(
                try await fixture.send(
                    .PUT, fixture.path("/storage-controller"),
                    body: UpdateStorageControllerRequest(storageControllerAgentId: agent), token: fixture.memberToken
                ).status == .forbidden)
            let project = try fixture.project.requireID()
            #expect(
                try await fixture.send(
                    .PUT, fixture.path("/projects/\(project)"),
                    body: UpsertCephProjectAccessRequest(
                        clientName: "client.a", keyring: nil, storagePoolName: "a", cephPoolName: "rbd", namespace: "a")
                ).status == .conflict)
            #expect(
                try await fixture.send(
                    .PUT, fixture.path(),
                    body: UpdateExternalCephClusterRequest(
                        monEndpoints: ["v2:a:3300"], clientName: "client.a", keyring: nil)
                ).status == .conflict)
        }
    }

    @Test(
        "Values that end up in cephadm's arguments are checked",
        arguments: [
            CreateManagedCephClusterRequest(clusterNetwork: "10.0.0.1"),
            CreateManagedCephClusterRequest(clusterNetwork: "--help"),
            CreateManagedCephClusterRequest(containerImage: "--privileged:x"),
            CreateManagedCephClusterRequest(containerImage: "ceph:v20 --x"),
            CreateManagedCephClusterRequest(containerImage: "ceph"),
        ])
    func validation(request: CreateManagedCephClusterRequest) {
        var request = request
        #expect(throws: Abort.self) { try request.validate() }
    }

    @Test("The defaults and usual values pass, and a network loses its host bits")
    func validValues() throws {
        var request = CreateManagedCephClusterRequest(
            clusterNetwork: "10.1.0.5/24", containerImage: "registry.local:5000/ceph/ceph@sha256:abc123")
        try request.validate()
        #expect(request.clusterNetwork == "10.1.0.0/24")
        #expect(
            try ManagedCephCluster.validatedImage(ManagedCephCluster.defaultImage) == ManagedCephCluster.defaultImage)
    }

    // MARK: The storage controller

    @Test("Another host starts over under a new identity as long as no cluster was seen")
    func changeController() async throws {
        try await withFixture { fixture in
            let first = try await fixture.addAgent("a")
            let second = try await fixture.addAgent("b")
            _ = try await fixture.create(controller: first)
            let before = try #require(try await fixture.desired(first))
            let changed = try await fixture.send(
                .PUT, fixture.path("/storage-controller"),
                body: UpdateStorageControllerRequest(storageControllerAgentId: second))
            #expect(changed.status == .ok)
            let after = try #require(try await fixture.desired(second))
            #expect(after.clusterID == before.clusterID)
            #expect(after.fsid != before.fsid)
            #expect(after.generation == 2)
            #expect(after.hasController)
            #expect(try await fixture.desired(first)?.hasController == false)

            // The first host finished after all.
            try await fixture.report(fixture.created(before), from: first)
            #expect(try await fixture.current().management?.bootstrappedAt == nil)
            // Nor does an attempt under another identity count for the new one.
            try await fixture.report(fixture.created(after, fsid: before.fsid), from: second)
            #expect(try await fixture.current().management?.bootstrappedAt == nil)

            try await fixture.report(fixture.created(after), from: second)
            #expect(try await fixture.current().management?.bootstrappedAt != nil)
            let late = try await fixture.send(
                .PUT, fixture.path("/storage-controller"),
                body: UpdateStorageControllerRequest(storageControllerAgentId: first))
            #expect(late.status == .conflict)
            #expect(try await fixture.desired(second)?.fsid == after.fsid)
        }
    }

    @Test("The host that is the storage controller can't leave, and a missing one is reported")
    func controllerStays() async throws {
        try await withFixture { fixture in
            let controller = try await fixture.addAgent("a")
            _ = try await fixture.create()
            let refusal = try await fixture.send(.DELETE, "/api/agents/\(controller)")
            #expect(refusal.status == .conflict)
            #expect(try refusal.content.decode(ErrorBody.self).reason.contains("storage controller"))

            let row = try #require(try await Agent.find(controller, on: fixture.app.db))
            row.lastHeartbeat = Date().addingTimeInterval(-600)
            try await row.save(on: fixture.app.db)
            #expect(try await fixture.current().management?.storageControllerIssue?.contains("'a' is offline") == true)
        }
    }

    @Test("An agent that becomes the storage controller while it is being deregistered goes, and can be replaced")
    func controllerIsChosenDuringDeregistration() async throws {
        try await withFixture(connections: 3) { fixture in
            let controller = try await fixture.addAgent("a")
            let siteID = try fixture.site.requireID()
            let deregistration = try await fixture.app.db.transaction { db in
                try await Site.lockMembership(siteID, for: .share, on: db)
                _ = try await ManagedCephCluster.create(
                    CreateManagedCephClusterRequest(storageControllerAgentId: controller), at: fixture.site, on: db)
                let deregistration = Task { try await fixture.send(.DELETE, "/api/agents/\(controller)").status }
                // It has seen no cluster, and now waits for this transaction.
                let sql = try #require(fixture.app.db as? any SQLDatabase)
                var isWaiting = false
                for _ in 0..<200 where !isWaiting {
                    try await Task.sleep(for: .milliseconds(50))
                    isWaiting =
                        try await sql.raw(
                            """
                            SELECT 1 FROM pg_stat_activity
                            WHERE datname = current_database() AND wait_event_type = 'Lock'
                            """
                        ).first() != nil
                }
                #expect(isWaiting)
                return deregistration
            }
            // Its credentials are gone by then, so it can't stay.
            #expect(try await [.noContent, .accepted].contains(deregistration.value))
            #expect(try await Agent.find(controller, on: fixture.app.db) == nil)
            #expect(try await fixture.current().management?.storageControllerIssue != nil)
            let next = try await fixture.addAgent("b")
            let handover = try await fixture.send(
                .PUT, fixture.path("/storage-controller"),
                body: UpdateStorageControllerRequest(storageControllerAgentId: next))
            #expect(handover.status == .ok)
            #expect(try await fixture.desired(next)?.hasController == true)
        }
    }

    // MARK: Convergence

    @Test("A failed attempt and a silent controller both show as degraded until the cluster is there")
    func degraded() async throws {
        try await withFixture { fixture in
            let controller = try await fixture.addAgent("a")
            _ = try await fixture.create()
            let desired = try #require(try await fixture.desired(controller))
            try await fixture.report(
                ObservedCephCluster(
                    clusterId: desired.clusterID, observedGeneration: 0, lastError: "no space left",
                    failedGeneration: 1, hostname: "host"), from: controller)
            var management = try #require(try await fixture.current().management)
            #expect(management.conditions.degraded?.reason == "no space left")
            #expect(management.hosts.first?.issue == "no space left")

            // It tries again, and then nothing is heard for too long.
            let progress = ObservedCephCluster(
                clusterId: desired.clusterID, observedGeneration: 0, phase: "creating the cluster", hostname: "host")
            let cluster = try #require(try await CephCluster.query(on: fixture.app.db).first())
            cluster.lastError = nil
            cluster.failedGeneration = nil
            cluster.convergenceDeadline = Date().addingTimeInterval(-1)
            try await cluster.save(on: fixture.app.db)
            try await fixture.app.agentMaintenance.sweepStuckConvergence(at: ClusterClock.read(on: fixture.app.db))
            management = try #require(try await fixture.current().management)
            #expect(management.conditions.degraded?.reason.contains("the storage controller did not report") == true)

            try await fixture.report(progress, from: controller)
            management = try #require(try await fixture.current().management)
            #expect(management.conditions.degraded != nil)
            #expect(management.conditions.phase == "creating the cluster")

            try await fixture.report(fixture.created(desired), from: controller)
            management = try #require(try await fixture.current().management)
            #expect(management.conditions.converged)
            #expect(management.conditions.degraded == nil)
        }
    }

    // MARK: Removing

    @Test("A cluster that exists is only forgotten, and only when asked for that")
    func delete() async throws {
        try await withFixture { fixture in
            let controller = try await fixture.addAgent("a")
            _ = try await fixture.create()
            #expect(try await fixture.send(.DELETE, fixture.path()).status == .noContent)
            #expect(try await fixture.desired(controller) == nil)

            _ = try await fixture.create()
            let desired = try #require(try await fixture.desired(controller))
            try await fixture.report(fixture.created(desired), from: controller)
            let refusal = try await fixture.send(.DELETE, fixture.path())
            #expect(refusal.status == .conflict)
            #expect(try refusal.content.decode(ErrorBody.self).reason.contains("leaveRunning=true"))
            #expect(try await fixture.send(.DELETE, fixture.path("?leaveRunning=true")).status == .noContent)

            // Its controller may not have heard of that yet.
            try await fixture.report(fixture.created(desired), from: controller)
            #expect(try await CephCluster.query(on: fixture.app.db).count() == 0)
            #expect(try await CephClusterHostRecord.query(on: fixture.app.db).count() == 0)
        }
    }
}
