import AppTestSupport
import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import App

/// The history of labels: what it says, who may read it, and that it can't be
/// lost or changed (issue #1839). That every kind of resource and every way to
/// change a label is recorded is checked by `withLabelHistoryChecked` in the
/// label suites.
@Suite("Label History", .serialized, .postgresFixture)
struct LabelHistoryTests {
    private struct Change: Content {
        let resourceType: String
        let resourceID: UUID
        let resourceName: String?
        let projectID: UUID?
        let key: String
        let oldValue: String?
        let newValue: String?
        let actorType: String
        let actorID: UUID?
        let actorName: String?
        let createdAt: Date
    }

    private struct Page: Content {
        let items: [Change]
        let total: Int
    }

    private struct Fixture {
        let app: Application
        let organization: Organization
        let project: Project
        let admin: User
        let adminToken: String
        let memberToken: String

        func history(
            _ query: String = "", of organization: Organization? = nil, as token: String? = nil
        ) async throws -> (status: HTTPStatus, page: Page?) {
            let path = "/api/organizations/\(try (organization ?? self.organization).requireID())/label-changes\(query)"
            var result: (HTTPStatus, Page?) = (.internalServerError, nil)
            try await app.test(.GET, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? adminToken)
            } afterResponse: { response in
                result = (response.status, try? response.content.decode(Page.self))
            }
            return result
        }

        func setLabels(_ labels: [String: String]) async throws {
            try await app.test(.PUT, "/api/projects/\(try project.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
                try req.content.encode(["labels": labels])
            } afterResponse: { response in
                #expect(response.status == .ok)
            }
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "History Org")
            let project = try await builder.createProject(
                name: "Web", description: "d", organization: organization)
            var users: [(User, String)] = []
            for role in ["admin", "viewer"] {
                let user = try await builder.createUser(
                    username: "history-\(role)", email: "history-\(role)@example.com")
                try await builder.addUserToOrganization(user: user, organization: organization, role: role)
                users.append((user, try await user.generateAPIKey(on: app.db)))
            }
            try await test(
                Fixture(
                    app: app, organization: organization, project: project, admin: users[0].0,
                    adminToken: users[0].1, memberToken: users[1].1))
        }
    }

    @Test("The labels of a resource at any past time can be worked out from its history")
    func pastLabelsCanBeWorkedOut() async throws {
        try await withFixture { fixture in
            let steps: [[String: String]] = [
                ["team": "web"], ["team": "web", "tier": "prod"], ["team": "db", "tier": "prod"], ["tier": "prod"], [:],
                ["team": "web"],
            ]
            let sql = try #require(fixture.app.db as? any SQLDatabase)
            var instants: [Date] = []
            for labels in steps {
                try await fixture.setLabels(labels)
                instants.append(
                    try #require(
                        await sql.raw("SELECT clock_timestamp() AS now").first(decodingColumn: "now", as: Date.self)))
            }

            let resource = "?resourceType=project&resourceID=\(try fixture.project.requireID())"
            for (labels, instant) in zip(steps, instants) {
                let page = try #require(
                    await fixture.history("\(resource)&to=\(instant.timeIntervalSince1970)").page)
                var replayed: [String: String] = [:]
                for change in page.items.reversed() {
                    #expect(replayed[change.key] == change.oldValue)
                    replayed[change.key] = change.newValue
                }
                #expect(replayed == labels)
            }

            let all = try #require(await fixture.history(resource).page)
            #expect(all.total == 6)
            #expect(all.items.allSatisfy { $0.actorType == "user" && $0.actorID == fixture.admin.id })
            #expect(all.items.allSatisfy { $0.actorName == "history-admin" && $0.resourceName == "Web" })
            let tier = try #require(await fixture.history("\(resource)&key=tier").page)
            #expect(tier.items.map(\.newValue) == [nil, "prod"])

            // The time a response shows has no fraction, and still includes the change.
            let newest = try #require(all.items.first).createdAt.formatted(.iso8601)
            #expect(try #require(await fixture.history("\(resource)&to=\(newest)").page).total == 6)
        }
    }

    @Test("The history outlives the resource, and nobody can edit it")
    func historyOutlivesTheResource() async throws {
        try await withFixture { fixture in
            try await fixture.setLabels(["team": "web"])
            let projectID = try fixture.project.requireID()
            try await fixture.app.test(.DELETE, "/api/projects/\(projectID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.adminToken)
            } afterResponse: { response in
                #expect(response.status.code < 300)
            }
            #expect(try await Project.find(projectID, on: fixture.app.db) == nil)
            let page = try #require(await fixture.history("?resourceID=\(projectID)").page)
            #expect(page.items.map(\.newValue) == ["web"])

            let sql = try #require(fixture.app.db as? any SQLDatabase)
            await #expect(throws: (any Error).self) {
                try await sql.raw("UPDATE label_changes SET new_value = 'db'").run()
            }
            await #expect(throws: (any Error).self) { try await sql.raw("DELETE FROM label_changes").run() }
        }
    }

    @Test("Only an organization's admins read its history, and never another organization's")
    func onlyAdminsRead() async throws {
        try await withFixture { fixture in
            try await fixture.setLabels(["team": "web"])
            #expect(try await fixture.history(as: fixture.memberToken).status == .forbidden)

            let other = try await TestDataBuilder(db: fixture.app.db).createOrganization(name: "Other Org")
            other.labels = ["secret": "yes"]
            try await other.save(on: fixture.app.db)
            #expect(try await fixture.history(of: other).status == .forbidden)
            let own = try #require(await fixture.history("?organizationID=\(try other.requireID())").page)
            #expect(own.items.map(\.key) == ["team"])

            #expect(try await fixture.history("?resourceType=vms").status == .badRequest)
            #expect(try await fixture.history("?from=yesterday").status == .badRequest)
        }
    }

    @Test("A change is recorded with the caller that made it, or not at all")
    func attributionAndRollback() async throws {
        struct Undo: Error {}
        try await withFixture { fixture in
            let db = fixture.app.db
            let accountID = UUID()
            fixture.project.labels = ["team": "web"]
            try await fixture.project.save(labelsBy: .serviceAccount(accountID), on: db)

            await #expect(throws: Undo.self) {
                try await db.transaction { db in
                    fixture.project.labels = ["team": "db"]
                    try await fixture.project.save(labelsBy: .serviceAccount(accountID), on: db)
                    throw Undo()
                }
            }
            // The name doesn't stay behind on the connection.
            let project = try #require(await Project.find(fixture.project.id, on: db))
            project.labels = ["team": "ops"]
            try await project.save(on: db)

            let changes = try await LabelChange.query(on: db).sort(\.$createdAt).all()
            #expect(changes.map(\.newValue) == ["web", "ops"])
            #expect(
                changes.map { MutationActor(type: $0.actorType, id: $0.actorID) }
                    == [.serviceAccount(accountID), .system])
        }
    }

    @Test("Whoever may set labels in a place is told the ones it uses")
    func labelsInUse() async throws {
        struct Keys: Content, Equatable {
            struct Item: Content, Equatable {
                let key: String
                let values: [String]
            }
            let items: [Item]
        }
        try await withFixture { fixture in
            let builder = TestDataBuilder(db: fixture.app.db)
            let organizationID = try fixture.organization.requireID()
            let projectID = try fixture.project.requireID()
            try await fixture.setLabels(["team": "wbe", "tier": "prod"])
            try await fixture.setLabels(["team": "web"])
            for (name, labels) in [
                ("One", ["team": "db"]), ("Two", ["team": "web", "data": "secret"]), ("Three", ["data": "secret"]),
            ] {
                let other = try await builder.createProject(
                    name: name, description: "d", organization: fixture.organization)
                other.labels = labels
                try await other.save(on: fixture.app.db)
            }

            func keys(_ path: String, as token: String) async throws -> (status: HTTPStatus, keys: Keys?) {
                var result: (HTTPStatus, Keys?) = (.internalServerError, nil)
                try await fixture.app.test(.GET, "/api/\(path)/label-keys") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { response in
                    result = (response.status, try? response.content.decode(Keys.self))
                }
                return result
            }
            // Neither the corrected `wbe` nor the removed `tier` is suggested.
            #expect(
                try await keys("organizations/\(organizationID)", as: fixture.adminToken).keys
                    == Keys(items: [
                        .init(key: "data", values: ["secret"]), .init(key: "team", values: ["web", "db"]),
                    ]))
            #expect(
                try await keys("projects/\(projectID)", as: fixture.adminToken).keys
                    == keys("organizations/\(organizationID)", as: fixture.adminToken).keys)

            // An admin of one project learns nothing about the others.
            let projectAdmin = try await builder.createUser(
                username: "history-project", email: "history-project@example.com")
            try await builder.addUserToOrganization(user: projectAdmin, organization: fixture.organization)
            try await RoleBindingService.grant(
                principalType: .user, principalID: projectAdmin.requireID(), role: .admin,
                nodeType: .project, nodeID: projectID, createdBy: nil, on: fixture.app.db)
            let projectToken = try await projectAdmin.generateAPIKey(on: fixture.app.db)
            #expect(
                try await keys("projects/\(projectID)", as: projectToken).keys
                    == Keys(items: [.init(key: "team", values: ["web"])]))
            #expect(try await keys("organizations/\(organizationID)", as: projectToken).status == .forbidden)
            for path in ["organizations/\(organizationID)", "projects/\(projectID)"] {
                #expect(try await keys(path, as: fixture.memberToken).status == .forbidden)
            }
        }
    }

    @Test("Labels that change while the project moves belong to the caller and the new organization")
    func changeWhileMoving() async throws {
        try await withFixture { fixture in
            let builder = TestDataBuilder(db: fixture.app.db)
            let other = try await builder.createOrganization(name: "Next Org")
            try await builder.addUserToOrganization(user: fixture.admin, organization: other, role: "admin")
            struct Move: Content {
                let organizationId: UUID
                let labels: [String: String]
            }
            let move = Move(organizationId: try other.requireID(), labels: ["team": "web"])
            try await fixture.app.test(.PUT, "/api/projects/\(try fixture.project.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.adminToken)
                try req.content.encode(move)
            } afterResponse: { response in
                #expect(response.status == .ok, "\(response.body.string)")
            }
            #expect(try #require(await fixture.history().page).total == 0)
            let changes = try #require(await fixture.history(of: other).page).items
            #expect(changes.map(\.newValue) == ["web"])
            #expect(changes.map(\.actorID) == [fixture.admin.id])
        }
    }

    @Test("Naming who changes labels is refused outside a transaction, where it would do nothing")
    func attributionTakesATransaction() async throws {
        try await withFixture { fixture in
            await #expect(throws: Abort.self) {
                try await LabelChange.attribute(to: .user(UUID()), on: fixture.app.db)
            }
        }
    }

    @Test("A change happens when it is committed, not when the row is written")
    func timeOfCommit() async throws {
        try await withFixture { fixture in
            let written = try await fixture.app.db.transaction { db in
                fixture.project.labels = ["team": "web"]
                try await fixture.project.save(labelsBy: .user(fixture.admin.requireID()), on: db)
                #expect(try await LabelChange.query(on: db).count() == 0)
                let sql = try #require(db as? any SQLDatabase)
                return try #require(
                    await sql.raw("SELECT clock_timestamp() AS now").first(decodingColumn: "now", as: Date.self))
            }
            let change = try #require(await LabelChange.query(on: fixture.app.db).first())
            #expect(change.createdAt >= written)
            #expect(change.actorID == fixture.admin.id)
        }
    }

    @Test("Every table with labels has a history, which starts with the labels that were already there")
    func everyTableIsCovered() async throws {
        try await withFixture { fixture in
            let sql = try #require(fixture.app.db as? any SQLDatabase)
            let labeled = try await sql.raw(
                """
                SELECT table_name FROM information_schema.columns
                WHERE table_schema = 'public' AND column_name = 'labels' AND data_type = 'jsonb'
                """
            ).all(decodingColumn: "table_name", as: String.self)
            // Groups came later, with a migration of their own. The labels of a policy
            // are the ones it matches on. It carries none.
            let recorded = LabeledTables.all.map(\.name) + [App.Group.schema]
            #expect(Set(labeled).subtracting([AccessPolicy.schema]) == Set(recorded))

            try await AddLabelsToGroups().revert(on: fixture.app.db)
            try await AddManagedObjectStorageGateways().revert(on: fixture.app.db)
            try await AddPrivateObjectStorage().revert(on: fixture.app.db)
            try await AddObjectStorageUsage().revert(on: fixture.app.db)
            try await CreateServiceBucketRoles().revert(on: fixture.app.db)
            try await CreateObjectStorageRoles().revert(on: fixture.app.db)
            try await CreateObjectStorageKeys().revert(on: fixture.app.db)
            try await CreateObjectStorageBuckets().revert(on: fixture.app.db)
            try await RecordLabelChanges().revert(on: fixture.app.db)
            fixture.project.labels = ["team": "web", "tier": "prod"]
            try await fixture.project.save(on: fixture.app.db)
            try await RecordLabelChanges().prepare(on: fixture.app.db)
            try await CreateObjectStorageBuckets().prepare(on: fixture.app.db)
            try await CreateObjectStorageKeys().prepare(on: fixture.app.db)
            try await CreateObjectStorageRoles().prepare(on: fixture.app.db)
            try await CreateServiceBucketRoles().prepare(on: fixture.app.db)
            try await AddObjectStorageUsage().prepare(on: fixture.app.db)
            try await AddPrivateObjectStorage().prepare(on: fixture.app.db)
            try await AddManagedObjectStorageGateways().prepare(on: fixture.app.db)
            try await AddLabelsToGroups().prepare(on: fixture.app.db)
            let page = try #require(await fixture.history().page)
            #expect(Set(page.items.map(\.key)) == ["team", "tier"])
            #expect(page.items.allSatisfy { $0.oldValue == nil && $0.actorType == "system" })
        }
    }
}
