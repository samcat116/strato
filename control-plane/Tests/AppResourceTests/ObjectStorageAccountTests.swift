import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("The space of projects on S3 gateways", .serialized, .postgresFixture)
struct ObjectStorageAccountTests {
    private typealias Space = ObjectStorageAccountResponse
    private struct ErrorBody: Content { let reason: String }

    /// A site with a gateway and its agent.
    private func withGateway(_ test: (ManagedCephFixture, _ agent: UUID) async throws -> Void) async throws {
        try await withManagedCephFixture { fixture in
            let agent = try await fixture.addAgent("a", capabilities: [AgentProtocolCompatibility.objectStorage])
            let response = try await fixture.send(
                .PUT, sitePath(fixture),
                body: UpsertObjectStorageGatewayRequest(
                    endpoint: "https://s3.example.com", accessKey: "admin", secretKey: "secret"))
            #expect(response.status == .ok)
            try await test(fixture, agent)
        }
    }

    private func sitePath(_ fixture: ManagedCephFixture) throws -> String {
        "/api/sites/\(try fixture.site.requireID())/object-storage"
    }

    private func path(_ fixture: ManagedCephFixture, project: Project? = nil) throws -> String {
        "/api/projects/\(try (project ?? fixture.project).requireID())/object-storage/\(try fixture.site.requireID())"
    }

    private func reserve(
        _ fixture: ManagedCephFixture, _ size: Int, project: Project? = nil, token: String? = nil
    ) async throws -> TestingHTTPResponse {
        try await fixture.send(
            .PUT, path(fixture, project: project), body: ReserveObjectStorageRequest(reservedGB: size), token: token)
    }

    private func current(_ fixture: ManagedCephFixture) async throws -> Space {
        try await fixture.send(.GET, path(fixture)).content.decode(Space.self)
    }

    private func desired(_ fixture: ManagedCephFixture, _ agent: UUID) async throws -> DesiredObjectStorage {
        let message = try await DesiredStateAssembler(app: fixture.app).assemble(agentId: agent.uuidString)
        return try #require(message.optionalObjectStorage)
    }

    /// Reports what is wanted as done, unless `problem` says what went wrong.
    private func report(
        _ fixture: ManagedCephFixture, _ desired: DesiredObjectStorage, from agent: UUID, problem: String? = nil,
        cluster: String = "cluster-1"
    ) async throws {
        let row = try #require(try await Agent.find(agent, on: fixture.app.db))
        var report = ObservedStateReport(agentId: agent.uuidString, vms: [], resources: row.resources)
        report.objectStorage = ObservedObjectStorage(
            gatewayId: desired.gatewayID, generation: desired.generation, release: "tentacle", clusterId: cluster,
            accounts: desired.accounts.values.map {
                ObservedObjectAccount(accountId: $0.accountID, generation: $0.generation, lastError: problem)
            })
        await fixture.app.agentService.applyObservedStateReport(
            try MessageEnvelope(message: report), fromAgentKey: row.identity.key)
    }

    @Test("Reserved space becomes an account in the organization's tenant, and is gone once the gateway says so")
    func lifecycle() async throws {
        try await withGateway { fixture, agent in
            #expect(try await fixture.send(.GET, path(fixture)).status == .notFound)
            var space = try await reserve(fixture, 5).content.decode(Space.self)
            #expect((space.status, space.reservedGB) == (.pending, 5))
            #expect(space.accountId.wholeMatch(of: /RGW[0-9]{17}/) != nil)
            #expect(space.tenant.wholeMatch(of: /[a-z][a-z0-9]{9}/) != nil)

            var wanted = try await desired(fixture, agent)
            let account = try #require(wanted.accounts.values.first)
            #expect((account.accountID, account.tenant) == (space.accountId, space.tenant))
            #expect((account.maxBytes, account.isDeleted) == (5 << 30, false))
            #expect(!wanted.hasClusterID)
            try await report(fixture, wanted, from: agent)
            #expect(try await current(fixture).status == .ready)
            #expect(try await desired(fixture, agent).clusterID == "cluster-1")

            #expect(try await reserve(fixture, 8).content.decode(Space.self).status == .pending)
            // News about the earlier size says nothing about this one.
            try await report(fixture, wanted, from: agent)
            #expect(try await current(fixture).status == .pending)
            wanted = try await desired(fixture, agent)
            #expect(wanted.accounts.values.map(\.maxBytes) == [8 << 30])
            try await report(fixture, wanted, from: agent, problem: "It is full")
            space = try await current(fixture)
            #expect((space.status, space.lastError) == (.error, "It is full"))
            try await report(fixture, wanted, from: agent)
            #expect(try await current(fixture).status == .ready)

            #expect(try await fixture.send(.DELETE, path(fixture)).status == .accepted)
            #expect(try await fixture.send(.DELETE, path(fixture)).status == .accepted)
            #expect(try await current(fixture).status == .deleting)
            #expect(try await reserve(fixture, 9).status == .conflict)
            // Neither is it gone because it was there before.
            try await report(fixture, wanted, from: agent)
            wanted = try await desired(fixture, agent)
            #expect(wanted.accounts.values.map(\.isDeleted) == [true])
            try await report(fixture, wanted, from: agent)
            #expect(try await fixture.send(.GET, path(fixture)).status == .notFound)
            #expect(try await desired(fixture, agent).accounts.values.isEmpty)
        }
    }

    @Test("Projects of one organization share its tenant, but not an account")
    func tenants() async throws {
        try await withGateway { fixture, _ in
            let organization = try #require(
                try await Organization.find(fixture.project.$organization.id, on: fixture.app.db))
            let other = try await fixture.builder.createProject(name: "B", description: "", organization: organization)
            let first = try await reserve(fixture, 1).content.decode(Space.self)
            let second = try await reserve(fixture, 1, project: other).content.decode(Space.self)
            #expect(first.tenant == second.tenant)
            #expect(first.accountId != second.accountId)

            let stranger = try await fixture.builder.createProject(
                name: "C", description: "",
                organization: try await fixture.builder.createOrganization(name: "Elsewhere"))
            #expect(try await reserve(fixture, 1, project: stranger).status == .notFound)
        }
    }

    @Test("The space counts against the project's quota in full until the gateway has let it go")
    func quota() async throws {
        try await withGateway { fixture, agent in
            let quota = ResourceQuota(
                name: "tight", projectID: try fixture.project.requireID(), maxVCPUs: 1, maxMemory: 1, maxStorage: 1,
                maxVMs: 1, maxObjectStorage: 10 << 30)
            try await quota.save(on: fixture.app.db)
            func reserved() async throws -> Int64 {
                try #require(try await ResourceQuota.find(quota.id, on: fixture.app.db)).reservedObjectStorage
            }
            #expect(try await reserve(fixture, 11).status == .forbidden)
            #expect(try await fixture.send(.GET, path(fixture)).status == .notFound)
            #expect(try await reserve(fixture, 6).status == .ok)
            // Only the difference is asked for.
            #expect(try await reserve(fixture, 10).status == .ok)
            #expect(try await reserved() == 10 << 30)
            let refused = try await reserve(fixture, 12)
            #expect(refused.status == .forbidden)
            #expect(try refused.content.decode(ErrorBody.self).reason.contains("'tight'"))
            try await report(fixture, try await desired(fixture, agent), from: agent)

            // The gateway lets the project store more until it hears of less.
            #expect(try await reserve(fixture, 4).status == .ok)
            #expect(try await reserved() == 10 << 30)
            try await report(fixture, try await desired(fixture, agent), from: agent, problem: "It is down")
            #expect(try await reserved() == 10 << 30)
            #expect(try await reserve(fixture, 7).status == .ok)
            let wanted = try await desired(fixture, agent)
            #expect(try await reserve(fixture, 4).status == .ok)
            try await report(fixture, wanted, from: agent)
            #expect(try await reserved() == 10 << 30)
            try await report(fixture, try await desired(fixture, agent), from: agent)
            #expect(try await reserved() == 4 << 30)

            _ = try await fixture.send(.DELETE, path(fixture))
            #expect(try await reserved() == 4 << 30)
            try await report(fixture, try await desired(fixture, agent), from: agent)
            #expect(try await reserved() == 0)
        }
    }

    @Test("Members can look at the space but not take any, and sizes have limits")
    func permissions() async throws {
        try await withGateway { fixture, _ in
            #expect(try await reserve(fixture, 1, token: fixture.memberToken).status == .forbidden)
            #expect(try await reserve(fixture, 0).status == .badRequest)
            #expect(try await reserve(fixture, ReserveObjectStorageRequest.maxGB + 1).status == .badRequest)
            _ = try await reserve(fixture, 1)
            #expect(try await fixture.send(.DELETE, path(fixture), token: fixture.memberToken).status == .forbidden)
        }
    }

    @Test("A project with space can't go away or elsewhere")
    func projectStays() async throws {
        try await withGateway { fixture, agent in
            _ = try await reserve(fixture, 1)
            let project = "/api/projects/\(try fixture.project.requireID())"
            let refused = try await fixture.send(.DELETE, project)
            #expect(refused.status == .conflict)
            #expect(try refused.content.decode(ErrorBody.self).reason.contains("object storage"))
            let elsewhere = try await fixture.builder.createOrganization(name: "Elsewhere")
            let move = try await fixture.send(
                .POST, project + "/transfer", body: ["organizationId": try elsewhere.requireID().uuidString])
            #expect(move.status == .conflict)

            _ = try await fixture.send(.DELETE, path(fixture))
            try await report(fixture, try await desired(fixture, agent), from: agent)
            #expect(try await fixture.send(.DELETE, project).status == .noContent)
        }
    }

    @Test("Space moves with its project within the organization, where the site and the quotas allow it")
    func movesWithin() async throws {
        try await withGateway { fixture, agent in
            let db = fixture.app.db
            let organization = try #require(try await Organization.find(fixture.project.$organization.id, on: db))
            func folder(_ name: String, limit: Int64) async throws -> UUID {
                let folder = try await fixture.builder.createOU(name: name, description: "", organization: organization)
                try await ResourceQuota(
                    name: name, organizationalUnitID: folder.requireID(), maxVCPUs: 9, maxMemory: 9 << 30,
                    maxStorage: 9 << 30, maxVMs: 9, maxObjectStorage: limit << 30
                ).save(on: db)
                return try folder.requireID()
            }
            func move(to folder: UUID) async throws -> TestingHTTPResponse {
                try await fixture.send(
                    .POST, "/api/projects/\(fixture.project.requireID())/transfer",
                    body: ["organizationalUnitId": folder.uuidString])
            }
            let small = try await folder("small", limit: 4)
            let big = try await folder("big", limit: 5)
            _ = try await reserve(fixture, 5)
            let refused = try await move(to: small)
            #expect(refused.status == .forbidden)
            #expect(try refused.content.decode(ErrorBody.self).reason.contains("'small'"))
            #expect(try await move(to: big).status == .ok)
            let quota = try await ResourceQuota.query(on: db).filter(\.$name == "big").first()
            #expect(quota?.reservedObjectStorage == 5 << 30)

            // A site of that folder only.
            let site = try #require(try await Site.find(fixture.site.requireID(), on: db))
            site.$organization.id = nil
            site.$organizationalUnit.id = big
            try await site.save(on: db)
            let other = try await folder("other", limit: 9)
            let left = try await move(to: other)
            #expect(left.status == .conflict)
            #expect(try left.content.decode(ErrorBody.self).reason.contains("doesn't serve"))
            #expect(try await desired(fixture, agent).accounts.values.count == 1)
        }
    }

    @Test("A project that moved while it reserved space gets none on a site that it left")
    func movedMeanwhile() async throws {
        try await withGateway { fixture, _ in
            let db = fixture.app.db
            let gateway = try #require(try await ObjectStorageGateway.query(on: db).first()).requireID()
            // As the request saw the project before it had the lock.
            let before = fixture.project
            let elsewhere = try await fixture.builder.createOrganization(name: "Elsewhere").requireID()
            let project = try #require(try await Project.find(before.requireID(), on: db))
            project.$organization.id = elsewhere
            try await project.save(on: db)
            await #expect(throws: Abort.self) {
                try await db.transaction { db in
                    _ = try await ObjectStorageAccounts.reserve(1 << 30, for: before, on: gateway, in: db)
                }
            }
            #expect(try await ObjectStorageAccount.query(on: db).count() == 0)
        }
    }

    @Test("Space on a site that no longer serves the project can shrink and be given up")
    func leftBehind() async throws {
        try await withGateway { fixture, _ in
            #expect(try await reserve(fixture, 5).status == .ok)
            let site = try #require(try await Site.find(fixture.site.requireID(), on: fixture.app.db))
            site.$organization.id = try await fixture.builder.createOrganization(name: "Elsewhere").requireID()
            try await site.save(on: fixture.app.db)

            #expect(try await current(fixture).reservedGB == 5)
            #expect(try await reserve(fixture, 6).status == .notFound)
            #expect(try await reserve(fixture, 4).status == .ok)
            #expect(try await fixture.send(.DELETE, path(fixture)).status == .accepted)
        }
    }

    @Test("A gateway with projects on it is kept, unless they are given up with it")
    func gatewayStays() async throws {
        try await withGateway { fixture, agent in
            _ = try await reserve(fixture, 1)
            try await report(fixture, try await desired(fixture, agent), from: agent)
            #expect(try await fixture.send(.DELETE, sitePath(fixture)).status == .conflict)

            // The data doesn't move with the address.
            let moved = UpsertObjectStorageGatewayRequest(endpoint: "https://new.example.com", accessKey: "admin")
            #expect(try await fixture.send(.PUT, sitePath(fixture), body: moved).status == .ok)
            #expect(try await desired(fixture, agent).clusterID == "cluster-1")

            let organization = try #require(
                try await Organization.find(fixture.project.$organization.id, on: fixture.app.db))
            // Enough of them that locking them in a wrong order shows.
            for name in ["B", "C", "D", "E", "F"] {
                let other = try await fixture.builder.createProject(
                    name: name, description: "", organization: organization)
                #expect(try await reserve(fixture, 1, project: other).status == .ok)
            }
            let path = try sitePath(fixture) + "?abandonAccounts=true"
            #expect(try await fixture.send(.DELETE, path).status == .noContent)
            #expect(try await ObjectStorageAccount.query(on: fixture.app.db).count() == 0)
            #expect(try await reserve(fixture, 1).status == .conflict)
        }
    }

    @Test("A gateway without projects may move to another cluster")
    func unusedGateway() async throws {
        try await withGateway { fixture, agent in
            try await report(fixture, try await desired(fixture, agent), from: agent)
            #expect(try await desired(fixture, agent).clusterID == "cluster-1")
            let moved = UpsertObjectStorageGatewayRequest(endpoint: "https://new.example.com", accessKey: "admin")
            _ = try await fixture.send(.PUT, sitePath(fixture), body: moved)
            #expect(try await !desired(fixture, agent).hasClusterID)
        }
    }

    @Test("Account numbers and tenant names have the form that the gateway takes")
    func names() {
        for _ in 0..<200 {
            #expect(ObjectStorageAccount.newAccountID().wholeMatch(of: /RGW[0-9]{17}/) != nil)
            #expect(ObjectStorageTenant.newName().wholeMatch(of: /[a-z][a-z0-9]{9}/) != nil)
        }
    }
}
