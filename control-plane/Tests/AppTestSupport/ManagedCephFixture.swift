import Crypto
import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// A site whose agents and Ceph cluster are only played.
package struct ManagedCephFixture {
    package static let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIP ceph"

    package let app: Application
    package let builder: TestDataBuilder
    package let site: Site
    package let project: Project
    package let token: String
    package let memberToken: String

    package init(
        app: Application, builder: TestDataBuilder, site: Site, project: Project, token: String, memberToken: String
    ) {
        self.app = app
        self.builder = builder
        self.site = site
        self.project = project
        self.token = token
        self.memberToken = memberToken
    }

    package func path(_ suffix: String = "") throws -> String {
        "/api/sites/\(try site.requireID())/ceph-cluster\(suffix)"
    }

    package func send(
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

    package func create(controller: UUID? = nil, copies: Int? = nil) async throws -> TestingHTTPResponse {
        try await send(
            .POST, path("/managed"),
            body: CreateManagedCephClusterRequest(storageControllerAgentId: controller, replicaCount: copies))
    }

    package func current() async throws -> CephClusterResponse {
        try await send(.GET, path()).content.decode(CephClusterResponse.self)
    }

    /// - Parameter problem: What the host lacks. Nil when it can run Ceph.
    package func addAgent(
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

    package func desired(_ agent: UUID) async throws -> DesiredCephCluster? {
        try await DesiredStateAssembler(app: app).assemble(agentId: agent.uuidString).optionalCephCluster
    }

    package func report(_ ceph: ObservedCephCluster, from agent: UUID) async throws {
        let row = try #require(try await Agent.find(agent, on: app.db))
        var report = ObservedStateReport(
            agentId: agent.uuidString, vms: [], resources: row.resources)
        report.cephCluster = ceph
        await app.agentService.applyObservedStateReport(
            try MessageEnvelope(message: report), fromAgentKey: row.identity.key)
    }

    /// What the controller reports once the cluster runs.
    package func created(_ desired: DesiredCephCluster, fsid: String? = nil) -> ObservedCephCluster {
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
            address: "10.0.0.1", network: "10.0.0.0/24", orchestratorKey: Self.key,
            controller: ObservedCephController(
                fsid: fsid ?? desired.fsid, orchestratorKey: Self.key,
                monEndpoints: ["v2:10.0.0.1:3300"], status: status))
    }

    // MARK: Hosts with disks

    /// Creates a cluster and has every host let its orchestrator in.
    /// - Returns: The storage controller.
    package func createWithMembers(_ agents: [String: UUID], copies: Int? = nil) async throws -> UUID {
        let controller = try #require(agents.min { $0.key < $1.key })
        _ = try await create(controller: controller.value, copies: copies)
        try await reportController(controller.value, name: controller.key)
        // In a fixed order, because the first three get the monitors.
        for (name, agent) in agents.sorted(by: { $0.key < $1.key }) where agent != controller.value {
            try await reportMember(agent, name: name)
        }
        return controller.value
    }

    package func reportMember(_ agent: UUID, name: String) async throws {
        let desired = try #require(try await desired(agent))
        try await report(
            ObservedCephCluster(
                clusterId: desired.clusterID, observedGeneration: desired.generation, hostname: name,
                address: "10.0.0.\(name.utf8.last!)", network: "10.0.0.0/24",
                orchestratorKey: desired.optionalOrchestratorKey), from: agent)
    }

    /// Reports the cluster as the storage controller finds it when everything it
    /// was asked for is done. `change` makes that differ.
    package func reportController(
        _ agent: UUID, name: String, osds: [ObservedCephOsd] = [], clients: [String]? = nil,
        generation: Int64? = nil, change: (inout ObservedCephCluster) -> Void = { _ in }
    ) async throws {
        let desired = try #require(try await desired(agent))
        var observed = created(desired)
        observed.hostname = name
        observed.address = "10.0.0.\(name.utf8.last!)"
        observed.observedGeneration = generation ?? desired.generation
        observed.controller.hosts.values = desired.controller.hosts.values.map {
            ObservedCephHost(hostname: $0.hostname, isEnrolled: true)
        }
        observed.controller.osds.values = osds
        if let pool = desired.controller.optionalPool {
            observed.controller.pool = ObservedCephPool(name: pool.name, storedBytes: 5, availableBytes: 90)
        }
        observed.controller.clients.values = clients ?? desired.controller.clients.values.map(\.name)
        change(&observed)
        try await report(observed, from: agent)
    }

    package func setOnline(_ isOnline: Bool, agent: UUID) async throws {
        let row = try #require(try await Agent.find(agent, on: app.db))
        row.lastHeartbeat = isOnline ? Date() : Date().addingTimeInterval(-600)
        try await row.save(on: app.db)
    }

    /// Adds a disk to the host. `mark` gives it to Ceph through the API.
    @discardableResult
    package func addDisk(_ serial: String, to agent: UUID, path: String = "/dev/sdb", mark: Bool = true) async throws
        -> UUID
    {
        let device = StorageDevice(
            agentID: agent, identityKind: .serial, identityValue: serial, devicePath: path,
            stablePath: "/dev/disk/by-id/\(serial)", sizeBytes: 1000, serial: serial, rotational: false, uses: [],
            state: .available, present: true, lastSeenAt: Date())
        try await device.save(on: app.db)
        let id = try device.requireID()
        if mark {
            let response = try await setEligible(true, disk: id)
            #expect(response.status == .ok)
        }
        return id
    }

    package func setEligible(_ isEligible: Bool, disk: UUID) async throws -> TestingHTTPResponse {
        try await send(.PATCH, "/api/storage-devices/\(disk)", body: ["osdEligible": isEligible])
    }

    package func grant(_ project: UUID, name: String? = nil) async throws -> TestingHTTPResponse {
        try await send(
            .PUT, path("/projects/\(project)/managed"), body: GrantManagedCephAccessRequest(storagePoolName: name))
    }
}

/// One connection, as in production, so that a request that needs a second one while
/// it holds a transaction fails here too.
package func withManagedCephFixture(
    connections: Int = 1, _ test: (ManagedCephFixture) async throws -> Void
) async throws {
    try await withTestApp(maxConnectionsPerEventLoop: connections) { app in
        app.secretsEncryption = SecretsEncryptionService(key: SymmetricKey(size: .bits256))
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
            ManagedCephFixture(
                app: app, builder: builder, site: site, project: project,
                token: try await admin.generateAPIKey(on: app.db),
                memberToken: try await member.generateAPIKey(on: app.db)))
    }
}
