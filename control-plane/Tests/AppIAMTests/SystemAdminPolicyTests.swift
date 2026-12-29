import AppTestSupport
import Fluent
import Foundation
import SQLKit
import SwiftSCIM
import Testing
import Vapor
import VaporTesting

@testable import App

/// System admins as policies (#2008).
@Suite("System admins as policies", .serialized, .postgresFixture)
struct SystemAdminPolicyTests {
    private typealias Policy = AccessPolicyController.Policy

    private struct Person {
        let user: User
        let token: String

        var id: UUID { user.id! }
    }

    private struct Fixture {
        let app: Application
        let organization: Organization
        let project: Project
        let root: Person
        /// Administers the organization.
        let olga: Person
        let bob: Person
        let group: Group

        func send(
            _ method: HTTPMethod, _ path: String, _ body: [String: Any]? = nil, as person: Person? = nil,
            token: String? = nil
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) }
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? (person ?? root).token)
                if let data {
                    req.headers.contentType = .json
                    req.body = ByteBuffer(data: data)
                }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        func body(
            _ name: String, who: [[String: Any]], _ changes: [String: Any] = [:]
        ) -> [String: Any] {
            [
                "name": name, "effect": "allow", "permissions": ["system-admin"], "who": who,
                "where": [["type": "platform", "id": IAMNode.platform.id.uuidString]],
            ].merging(changes) { $1 }
        }

        func add(_ name: String, who person: Person, _ changes: [String: Any] = [:]) async throws -> Policy {
            let response = try await send(.POST, "/api/policies", body(name, who: [Self.ref(person)], changes))
            try #require(response.status == .created, "\(response.body.string)")
            return try response.content.decode(Policy.self)
        }

        static func ref(_ person: Person) -> [String: Any] { ["type": "user", "id": person.id.uuidString] }

        /// Whether they reach the whole installation, as a list of all users does.
        func isAdmin(_ person: Person) async throws -> Bool {
            try await send(.GET, "/api/audit-events", as: person).status == .ok
        }

        /// What a server from before this change reads.
        func flag(_ person: Person) async throws -> Bool {
            struct Row: Decodable { let is_system_admin: Bool }
            let sql = try #require(app.db as? any SQLDatabase)
            return try #require(
                try await sql.raw("SELECT is_system_admin FROM users WHERE id = \(bind: person.id)")
                    .first(decoding: Row.self)
            ).is_system_admin
        }

        /// As a server from before this change writes it.
        func setFlag(_ person: Person, _ value: Bool) async throws {
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("UPDATE users SET is_system_admin = \(bind: value) WHERE id = \(bind: person.id)").run()
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        // Enough connections for a test that holds a lock while others wait for it.
        try await withTestApp(maxConnectionsPerEventLoop: 4) { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Acme")
            func person(_ name: String, admin: Bool = false) async throws -> Person {
                let user = try await builder.createUser(
                    username: name, email: "\(name)@example.com", isSystemAdmin: admin)
                return Person(user: user, token: try await user.generateAPIKey(on: app.db))
            }
            let olga = try await person("olga")
            try await builder.addUserToOrganization(user: olga.user, organization: organization, role: "admin")
            let bob = try await person("bob")
            try await builder.addUserToOrganization(user: bob.user, organization: organization)
            try await test(
                Fixture(
                    app: app, organization: organization,
                    project: builder.createProject(name: "Shop", description: "", organization: organization),
                    root: person("root", admin: true), olga: olga, bob: bob,
                    group: builder.createGroup(name: "Ops", description: "", organization: organization)))
        }
    }

    private func names(_ response: TestingHTTPResponse) throws -> [String] {
        try response.content.decode(PagedResponse<Policy>.self).items.map(\.name)
    }

    // MARK: - Giving and removing it

    @Test("A policy makes someone system admin until it ends or is deleted")
    func giveAndRemove() async throws {
        try await withFixture { fixture in
            let bob = fixture.bob
            #expect(try await !fixture.isAdmin(bob))
            let policy = try await fixture.add("bob-runs-it", who: bob)
            #expect(policy.organizationId == nil)
            #expect(policy.canChange)
            #expect(policy.where.map(\.type) == [.platform])
            #expect(try await fixture.isAdmin(bob))

            // It is in the lists of the place and of the person.
            let place = "/api/policies?where=platform/\(IAMNode.platform.id.uuidString.lowercased())"
            #expect(try names(await fixture.send(.GET, place)) == ["bob-runs-it", "root-system-admin"])
            let own = try await fixture.send(.GET, "/api/policies?who=user/\(bob.id)")
            #expect(try names(own).contains("bob-runs-it"))
            // Nobody else sees it, not even an organization's admin.
            #expect(try await fixture.send(.GET, place, as: fixture.olga).status == .forbidden)
            #expect(try await fixture.send(.GET, "/api/policies/\(policy.id)", as: fixture.olga).status == .notFound)
            let seen = try await fixture.send(.GET, "/api/policies?who=user/\(bob.id)", as: fixture.olga)
            #expect(try !names(seen).contains("bob-runs-it"))

            // An end date works for them like for anyone.
            let soon = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
            let edited = try await fixture.send(
                .PATCH, "/api/policies/\(policy.id)", ["revision": policy.revision, "until": soon])
            #expect(edited.status == .ok, "\(edited.body.string)")
            #expect(try await fixture.isAdmin(bob))
            try await RoleBinding.query(on: fixture.app.db).filter(\.$policyID == policy.id)
                .set(\.$expiresAt, to: Date().addingTimeInterval(-1)).update()
            #expect(try await !fixture.isAdmin(bob))

            #expect(try await fixture.send(.DELETE, "/api/policies/\(policy.id)").status == .noContent)
            #expect(try names(await fixture.send(.GET, place)) == ["root-system-admin"])

            let events = try await fixture.send(.GET, "/api/audit-events?eventType=iam.platform_admin_granted")
            #expect(events.body.string.contains(bob.id.uuidString), "\(events.body.string)")
        }
    }

    @Test("Only a system admin can give it, with a credential that covers it")
    func whoMayGive() async throws {
        try await withFixture { fixture in
            let body = fixture.body("mine", who: [Fixture.ref(fixture.olga)])
            let refused = try await fixture.send(.POST, "/api/policies", body, as: fixture.olga)
            #expect(refused.status == .forbidden, "\(refused.body.string)")
            // Not through a policy of their own organization either.
            for place in [
                ["type": "organization", "id": fixture.organization.id!.uuidString],
                ["type": "project", "id": fixture.project.id!.uuidString],
            ] {
                let sideways = body.merging(["where": [place]]) { $1 }
                #expect(
                    try await fixture.send(.POST, "/api/policies", sideways, as: fixture.olga).status == .badRequest)
                #expect(try await fixture.send(.POST, "/api/policies", sideways).status == .badRequest)
            }
            // The database refuses it as well.
            await #expect(throws: (any Error).self) {
                try await AccessPolicy(
                    organizationID: fixture.organization.requireID(), name: "sideways", effect: .allow,
                    permissions: ["viewer", "system-admin"]
                ).create(on: fixture.app.db)
            }

            let narrow = try await fixture.root.user.generateAPIKey(
                on: fixture.app.db,
                restriction: CredentialRestriction.validated(
                    actions: ["platform:inviteUser"], nodeType: nil, nodeID: nil))
            #expect(try await fixture.send(.POST, "/api/policies", body, token: narrow).status == .forbidden)
            let invitation: [String: Any] = [
                "username": "eve", "email": "eve@example.com", "displayName": "Eve", "isSystemAdmin": true,
            ]
            #expect(try await fixture.send(.POST, "/api/users", invitation, token: narrow).status == .forbidden)
            let plain = invitation.merging(["isSystemAdmin": false]) { $1 }
            #expect(try await fixture.send(.POST, "/api/users", plain, token: narrow).status == .ok)
            #expect(try await !fixture.isAdmin(fixture.olga))
        }
    }

    @Test(
        "It names people and nothing else, for the whole installation",
        arguments: ["group", "block", "more permissions", "more places", "condition", "everyone", "platform action"])
    func shape(_ fault: String) async throws {
        try await withFixture { fixture in
            let bob = Fixture.ref(fixture.bob)
            let platform = ["type": "platform", "id": IAMNode.platform.id.uuidString]
            let project = ["type": "project", "id": fixture.project.id!.uuidString]
            let changes: [String: Any] =
                switch fault {
                case "group": ["who": [bob, ["type": "group", "id": fixture.group.id!.uuidString]]]
                case "block": ["effect": "block"]
                case "more permissions": ["permissions": ["system-admin", "viewer"]]
                case "more places": ["where": [platform, project]]
                case "condition": ["when": "true"]
                case "everyone": ["everyone": true, "who": [] as [Any]]
                default: ["permissions": ["platform:readAuditEvents"]]
                }
            let response = try await fixture.send(
                .POST, "/api/policies", fixture.body("odd", who: [bob], changes))
            #expect(response.status == .badRequest, "\(response.body.string)")
            #expect(try await !fixture.isAdmin(fixture.bob))
        }
    }

    @Test("A policy can't be turned into one, or back")
    func noSwitching() async throws {
        try await withFixture { fixture in
            let viewer = try await fixture.add(
                "viewers", who: fixture.bob,
                [
                    "permissions": ["viewer"],
                    "where": [["type": "project", "id": fixture.project.id!.uuidString]],
                ])
            let up = try await fixture.send(
                .PATCH, "/api/policies/\(viewer.id)",
                [
                    "revision": viewer.revision, "permissions": ["system-admin"],
                    "where": [["type": "platform", "id": IAMNode.platform.id.uuidString]],
                ])
            #expect(up.status == .badRequest)
            let admin = try await fixture.add("bob-runs-it", who: fixture.bob)
            let down = try await fixture.send(
                .PATCH, "/api/policies/\(admin.id)",
                [
                    "revision": admin.revision, "permissions": ["viewer"],
                    "where": [["type": "project", "id": fixture.project.id!.uuidString]],
                ])
            #expect(down.status == .badRequest)
        }
    }

    // MARK: - The last one

    @Test("The last system admin without an end date stays")
    func lastOneStays() async throws {
        try await withFixture { fixture in
            let root = fixture.root
            let list = try await fixture.send(.GET, "/api/policies?where=platform/\(IAMNode.platform.id)")
            let policy = try #require(try list.content.decode(PagedResponse<Policy>.self).items.first)
            let soon = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
            let end: [String: Any] = ["revision": policy.revision, "until": soon]

            // Someone with an end date doesn't count.
            _ = try await fixture.add("bob-today", who: fixture.bob, ["until": soon])
            for attempt in [
                try await fixture.send(.DELETE, "/api/policies/\(policy.id)"),
                try await fixture.send(.PATCH, "/api/policies/\(policy.id)", end),
                try await fixture.send(.DELETE, "/api/users/\(root.id)", as: fixture.bob),
            ] {
                #expect(attempt.status == .conflict, "\(attempt.body.string)")
                #expect(attempt.body.string.contains("no system admin left"))
            }
            // Handing it over in one edit is fine.
            let handover = try await fixture.send(
                .PATCH, "/api/policies/\(policy.id)",
                ["revision": policy.revision, "who": [Fixture.ref(fixture.olga)]])
            #expect(handover.status == .ok, "\(handover.body.string)")
            #expect(try await !fixture.isAdmin(root))
            #expect(try await fixture.isAdmin(fixture.olga))
            #expect(try await fixture.send(.DELETE, "/api/users/\(root.id)", as: fixture.olga).status == .noContent)
        }
    }

    @Test("Two system admins can't remove each other at once")
    func removeEachOther() async throws {
        try await withFixture { fixture in
            let first = try #require(
                try await AccessPolicy.query(on: fixture.app.db)
                    .filter(\.$name == "root-system-admin").first())
            let second = try await fixture.add("bob-runs-it", who: fixture.bob)
            async let one = fixture.send(.DELETE, "/api/policies/\(first.requireID())", as: fixture.bob)
            async let two = fixture.send(.DELETE, "/api/policies/\(second.id)")
            let statuses = try await [one.status, two.status]
            #expect(statuses.count { $0 == .noContent } == 1, "\(statuses)")
            #expect(try await SystemAdmins.hasLasting(on: fixture.app.db))
        }
    }

    @Test(
        "Nobody removes someone who is being made the last system admin", arguments: ["delete", "SCIM", "SCIM delete"])
    func handoverDuringRemoval(_ way: String) async throws {
        try await withFixture { fixture in
            let (app, olga, bob) = (fixture.app, fixture.olga, fixture.bob)
            let organizationID = try fixture.organization.requireID()
            _ = try await fixture.add("olga-today", who: olga, ["until": soon])
            bob.user.source = .scim
            bob.user.scimProvisioned = true
            bob.user.scimOrganizationID = organizationID
            try await bob.user.save(on: app.db)
            let policyID = try #require(
                try await AccessPolicy.query(on: app.db).filter(\.$name == "root-system-admin").first()
            ).requireID()
            let (token, bobID) = (olga.token, bob.id)

            let removal = try await app.db.transaction { db in
                try await SystemAdmins.lock(on: db)
                try await RoleBinding.query(on: db).filter(\.$policyID == policyID)
                    .set(\.$principalID, to: bobID).update()
                let removal = Task {
                    if way == "delete" {
                        var status = HTTPStatus.ok
                        try await app.test(.DELETE, "/api/users/\(bobID)") { req in
                            req.headers.bearerAuthorization = BearerAuthorization(token: token)
                        } afterResponse: {
                            status = $0.status
                        }
                        return status == .conflict
                    }
                    let handler = UserSCIMHandler(db: app.db, organizationID: organizationID)
                    let context = SCIMRequestContext(
                        auth: .anonymous, baseURL: URL(string: "http://localhost/scim/v2")!,
                        request: SCIMRequest(method: .PUT, path: "/Users"))
                    do {
                        if way == "SCIM" {
                            _ = try await handler.replace(
                                id: bobID.uuidString, with: SCIMUser(userName: "bob", active: false), context: context)
                        } else {
                            try await handler.delete(id: bobID.uuidString, context: context)
                        }
                        return false
                    } catch is SCIMServerError {
                        return true
                    }
                }
                try await waitForLockWaiters(1, on: app.db)
                return removal
            }
            #expect(try await removal.value)
            #expect(try await SystemAdmins.hasLasting(on: app.db))
        }
    }

    private var soon: String { ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600)) }

    // MARK: - Servers from before this change

    @Test("The old flag and the policies say the same on every server")
    func flagFollows() async throws {
        try await withFixture { fixture in
            let bob = fixture.bob
            #expect(try await fixture.flag(fixture.root))

            // Policy to flag. One with an end date doesn't count for an older server.
            let policy = try await fixture.add("bob-runs-it", who: bob)
            #expect(try await fixture.flag(bob))
            let soon = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
            _ = try await fixture.send(
                .PATCH, "/api/policies/\(policy.id)", ["revision": policy.revision, "until": soon])
            #expect(try await !fixture.flag(bob))
            #expect(try await fixture.isAdmin(bob))
            _ = try await fixture.send(.DELETE, "/api/policies/\(policy.id)")

            // Flag to policy, and back.
            try await fixture.setFlag(bob, true)
            #expect(try await fixture.isAdmin(bob))
            try await fixture.setFlag(bob, true)
            #expect(try await SystemAdmins.bindings(on: fixture.app.db).filter(\.$principalID == bob.id).count() == 1)
            try await fixture.setFlag(bob, false)
            #expect(try await !fixture.isAdmin(bob))
            #expect(try await SystemAdmins.bindings(on: fixture.app.db).count() == 1)
        }
    }

    @Test("Updating turns each flag into a policy, and going back keeps the flags")
    func upgrade() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            _ = try await fixture.add("bob-runs-it", who: fixture.bob)
            let migration = MoveSystemAdminsToPolicies()
            try await migration.revert(on: db)
            #expect(try await fixture.flag(fixture.root))
            #expect(try await fixture.flag(fixture.bob))
            #expect(try await !fixture.flag(fixture.olga))

            // Two people whose names give the same policy name, and one that gives none.
            let builder = TestDataBuilder(db: db)
            for name in ["Bob.", "...", "bob_"] {
                let user = try await builder.createUser(username: name, email: "\(UUID())@example.com")
                try await fixture.setFlag(Person(user: user, token: ""), true)
            }
            try await migration.prepare(on: db)
            let names = try await AccessPolicy.query(on: db).filter(\.$organizationID == nil).all().map(\.name)
            #expect(names.count == 5)
            #expect(names.contains("root-system-admin"))
            #expect(names.contains("system-admin"))
            #expect(names.count { $0.hasPrefix("bob-system-admin") } == 3, "\(names)")
            // By this ID an older server looks up who has access to the installation.
            // It fails on a policy without an organization.
            let old = try await RoleBinding.query(on: db)
                .filter(\.$nodeID == IAMRoleDefinition.platformOwnerID).count()
            #expect(old == 0)
            #expect(try await fixture.isAdmin(fixture.root))
            #expect(try await fixture.isAdmin(fixture.bob))
            #expect(try await !fixture.isAdmin(fixture.olga))
        }
    }

    // MARK: - Use

    @Test("The policy of a system admin counts as used")
    func use() async throws {
        try await withTestApp { app in
            app.recordsPolicyUsage = true
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "root", email: "r@example.com", isSystemAdmin: true)
            let token = try await user.generateAPIKey(on: app.db)
            try await app.test(.GET, "/api/audit-events") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: {
                #expect($0.status == .ok)
            }
            await app.policyUsage.flush()
            let id = try #require(try await SystemAdmins.bindings(on: app.db).first()?.policyID)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await PolicyUsage.lastDays(of: [id], on: sql)[id] != nil)
        }
    }
}
