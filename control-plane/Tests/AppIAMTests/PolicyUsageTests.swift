import AppTestSupport
import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import App

/// When a policy was last used (#2039).
@Suite("Policy usage", .serialized, .postgresFixture)
struct PolicyUsageTests {
    private struct Row: Decodable, Equatable {
        let name: String
        let action: String
        let day: String
    }

    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let organization: Organization
        let project: Project
        let vm: VM
        let member: User
        let token: String
        let admin: String

        func policy(
            _ name: String, _ effect: AccessPolicyEffect, _ permissions: [String], when condition: String? = nil
        ) async throws -> UUID {
            let body: [String: Any?] = [
                "name": name, "effect": effect.rawValue, "permissions": permissions, "when": condition,
                "who": [["type": "user", "id": try member.requireID().uuidString]],
                "where": [["type": "virtual_machine", "id": try vm.requireID().uuidString]],
            ]
            let response = try await send(.POST, "/api/policies", body.compactMapValues { $0 }, as: admin)
            try #require(response.status == .created, "\(response.body.string)")
            return try response.content.decode(AccessPolicyController.Policy.self).id
        }

        @discardableResult
        func send(
            _ method: HTTPMethod, _ path: String, _ body: [String: Any]? = nil, as token: String
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) }
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                if let data {
                    req.headers.contentType = .json
                    req.body = ByteBuffer(data: data)
                }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        /// What is recorded about the policies that name the member.
        func recorded() async throws -> [Row] {
            await app.policyUsage.flush()
            let sql = try #require(app.db as? any SQLDatabase)
            return try await sql.raw(
                """
                SELECT p.name, u.action, u.last_day::text AS day
                FROM policy_usage u JOIN policies p ON p.id = u.policy_id
                WHERE p.name LIKE 'test-%' ORDER BY p.name, u.action
                """
            ).all(decoding: Row.self)
        }
    }

    private static let today = String(Date().formatted(.iso8601).prefix(10))

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            app.recordsPolicyUsage = true
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Acme")
            let project = try await builder.createProject(name: "Shop", description: "", organization: organization)
            let member = try await builder.createUser(username: "mia", email: "mia@example.com")
            try await builder.addUserToOrganization(user: member, organization: organization, role: "member")
            let admin = try await builder.createUser(username: "olga", email: "olga@example.com")
            try await builder.addUserToOrganization(user: admin, organization: organization, role: "admin")
            try await test(
                Fixture(
                    app: app, builder: builder, organization: organization, project: project,
                    vm: builder.createVM(name: "web", project: project), member: member,
                    token: member.generateAPIKey(on: app.db), admin: admin.generateAPIKey(on: app.db)))
        }
    }

    @Test("Each policy that allowed or blocked a request was used that day")
    func uses() async throws {
        try await withFixture { fixture in
            let path = "/api/vms/\(try fixture.vm.requireID())"
            let first = try await fixture.policy("test-first", .allow, ["vm:viewer"])
            _ = try await fixture.policy("test-second", .allow, ["vm:read", "vm:delete"])
            _ = try await fixture.policy("test-condition", .allow, ["vm:read"], when: "true")
            let block = try await fixture.policy("test-block", .block, ["vm:delete"])
            #expect(try await fixture.recorded().isEmpty)

            #expect(try await fixture.send(.GET, path, as: fixture.token).status == .ok)
            let reads = ["test-condition", "test-first", "test-second"].map {
                Row(name: $0, action: "vm:read", day: Self.today)
            }
            #expect(try await fixture.recorded().filter { $0.action == "vm:read" } == reads)

            // The block decided this one, not the policy that allows it.
            #expect(try await fixture.send(.DELETE, path, as: fixture.token).status == .forbidden)
            let deletes = try await fixture.recorded().filter { $0.action == "vm:delete" }
            #expect(deletes == [Row(name: "test-block", action: "vm:delete", day: Self.today)])

            for id in [first, block] {
                let shown = try await fixture.send(.GET, "/api/policies/\(id)", as: fixture.admin)
                let policy = try shown.content.decode(AccessPolicyController.Policy.self)
                #expect(policy.lastUsed == Self.today && policy.usageSince != nil)
            }

            // It goes with the policy.
            _ = try await fixture.send(.DELETE, "/api/policies/\(block)", as: fixture.admin)
            #expect(try await !fixture.recorded().contains { $0.name == "test-block" })
        }
    }

    @Test("Asking what one may do uses nothing")
    func questions() async throws {
        try await withFixture { fixture in
            let id = try await fixture.policy("test-first", .allow, ["vm:operator"])
            let response = try await fixture.send(
                .POST, "/api/authorization/check",
                [
                    "checks": [
                        [
                            "key": "restart", "action": "vm:restart",
                            "node": ["type": "virtual_machine", "id": try fixture.vm.requireID().uuidString],
                        ]
                    ]
                ], as: fixture.token)
            #expect(response.body.string.contains("\"restart\":true"))
            #expect(try await fixture.recorded().isEmpty)
            let shown = try await fixture.send(.GET, "/api/policies/\(id)", as: fixture.admin)
            #expect(try shown.content.decode(AccessPolicyController.Policy.self).lastUsed == nil)
        }
    }

    @Test("Seeing which labels are locked doesn't use the permission to unlock them")
    func locks() async throws {
        try await withFixture { fixture in
            let organization = try fixture.organization.requireID().uuidString
            let path = "/api/organizations/\(organization)/label-locks"
            let lock = try await fixture.send(.POST, path, ["key": "team"], as: fixture.admin)
            try #require(lock.status == .created, "\(lock.body.string)")
            let made = try await fixture.send(
                .POST, "/api/policies",
                [
                    "name": "test-labels", "effect": "allow", "permissions": ["label:manage"],
                    "who": [["type": "user", "id": try fixture.member.requireID().uuidString]],
                    "where": [["type": "organization", "id": organization]],
                ], as: fixture.admin)
            try #require(made.status == .created, "\(made.body.string)")

            let shown = try await fixture.send(.GET, path, as: fixture.token)
            #expect(shown.body.string.contains("\"canManage\":true"), "\(shown.body.string)")
            #expect(try await fixture.recorded().isEmpty)

            _ = try await fixture.send(.POST, path, ["key": "class"], as: fixture.token)
            #expect(try await fixture.recorded().map(\.action) == ["label:manage"])
        }
    }

    @Test("A day is written once, a later day replaces it, and a failed write is tried again")
    func days() async throws {
        try await withFixture { fixture in
            let id = try await fixture.policy("test-first", .allow, ["vm:operator"])
            let usage = fixture.app.policyUsage
            let decision = CedarCheckDecision(
                // The second one is a custom Cedar policy, or gone.
                allowed: true,
                determiningPolicyIDs: [PolicyDescriptor.policyID(id), PolicyDescriptor.policyID(UUID())],
                evaluationErrors: [])
            func day(_ day: String) throws -> Date { try Date("\(day)T23:59:00Z", strategy: .iso8601) }

            usage.note(decision.determiningPolicyIDs, action: "vm:stop", at: try day("2026-01-01"))
            #expect(try await fixture.recorded() == [Row(name: "test-first", action: "vm:stop", day: "2026-01-01")])

            let sql = try #require(fixture.app.db as? any SQLDatabase)
            try await sql.raw("DELETE FROM policy_usage").run()
            usage.note(decision.determiningPolicyIDs, action: "vm:stop", at: try day("2026-01-01"))
            #expect(try await fixture.recorded().isEmpty, "Known already")

            usage.note(decision.determiningPolicyIDs, action: "vm:stop", at: try day("2026-01-02"))
            #expect(try await fixture.recorded().map(\.day) == ["2026-01-02"])
            // Another server that is behind doesn't turn it back.
            usage.note(decision.determiningPolicyIDs, action: "vm:stop", at: try day("2026-01-01"))
            #expect(try await fixture.recorded().map(\.day) == ["2026-01-02"])

            try await sql.raw("ALTER TABLE policy_usage RENAME TO policy_usage_gone").run()
            usage.note(decision.determiningPolicyIDs, action: "vm:stop", at: try day("2026-01-03"))
            await usage.flush()
            try await sql.raw("ALTER TABLE policy_usage_gone RENAME TO policy_usage").run()
            #expect(try await fixture.recorded().map(\.day) == ["2026-01-02"])
            usage.note(decision.determiningPolicyIDs, action: "vm:stop", at: try day("2026-01-03"))
            #expect(try await fixture.recorded().map(\.day) == ["2026-01-03"])
        }
    }

    @Test("After 90 days without a change, a policy says which permissions nobody used")
    func unused() async throws {
        try await withFixture { fixture in
            let sql = try #require(fixture.app.db as? any SQLDatabase)
            let id = try await fixture.policy("test-first", .allow, ["vm:operator"])
            let block = try await fixture.policy("test-block", .block, ["vm:delete", "vm:stop"])
            func usage(_ id: UUID, as token: String? = nil) async throws -> AccessPolicyController.Usage {
                let response = try await fixture.send(
                    .GET, "/api/policies/\(id)/usage", as: token ?? fixture.admin)
                try #require(response.status == .ok, "\(response.body.string)")
                return try response.content.decode(AccessPolicyController.Usage.self)
            }
            for (action, days) in [("vm:read", 1), ("vm:restart", 89), ("vm:start", 91)] {
                try await sql.raw(
                    """
                    INSERT INTO policy_usage (policy_id, action, last_day)
                    VALUES (\(bind: id), \(bind: action), (now() AT TIME ZONE 'UTC')::date - \(bind: days)::int)
                    """
                ).run()
            }

            let early = try await usage(id)
            #expect(!early.enoughHistory && early.unused.isEmpty && early.withoutUnused == nil)
            #expect(early.actions.first { $0.action == "vm:read" }?.lastUsed == PolicyUsage.day(1))

            try await sql.raw(
                "UPDATE policies SET usage_since = now() - INTERVAL '100 days', updated_at = now() - INTERVAL '91 days'"
            ).run()
            let later = try await usage(id)
            #expect(later.enoughHistory && later.withoutUnused == ["vm:read", "vm:restart"])
            #expect(later.unused.contains("vm:start") && !later.unused.contains("vm:restart"))
            #expect(later.unused.count + 2 == later.actions.count)
            // The list counts from the last change too, or a policy that somebody has
            // just extended would be shown as unused.
            let listed = try await fixture.send(.GET, "/api/policies/\(id)", as: fixture.admin)
            let shown = try listed.content.decode(AccessPolicyController.Policy.self)
            #expect(shown.usageSince == later.since)

            // Without `volume:read` the volume couldn't stay in the policy, and the
            // organization needs its administrator.
            let volume = try await fixture.builder.createVolume(
                name: "data", project: fixture.project, createdBy: fixture.member)
            let both = try await fixture.send(
                .POST, "/api/policies",
                [
                    "name": "test-both", "effect": "allow", "permissions": ["vm:read", "volume:read"],
                    "who": [["type": "user", "id": try fixture.member.requireID().uuidString]],
                    "where": [
                        ["type": "virtual_machine", "id": try fixture.vm.requireID().uuidString],
                        ["type": "volume", "id": try volume.requireID().uuidString],
                    ],
                ], as: fixture.admin)
            try #require(both.status == .created, "\(both.body.string)")
            let admin = try #require(
                try await AccessPolicy.query(on: fixture.app.db).all().first { $0.permissions == ["admin"] })
            let kept = [
                try both.content.decode(AccessPolicyController.Policy.self).id, try admin.requireID(),
            ]
            for id in kept {
                try await sql.raw(
                    """
                    INSERT INTO policy_usage (policy_id, action, last_day)
                    VALUES (\(bind: id), 'vm:read', (now() AT TIME ZONE 'UTC')::date)
                    ON CONFLICT DO NOTHING
                    """
                ).run()
                try await sql.raw(
                    """
                    UPDATE policies SET usage_since = now() - INTERVAL '91 days', updated_at = NULL
                    WHERE id = \(bind: id)
                    """
                ).run()
                let answer = try await usage(id)
                #expect(answer.enoughHistory && !answer.unused.isEmpty && answer.withoutUnused == nil)
            }

            // Nobody tried, which doesn't make a block useless.
            let blocked = try await usage(block)
            #expect(blocked.unused == ["vm:delete", "vm:stop"] && blocked.withoutUnused == nil)

            // A custom role can get a permission without a change to the policy.
            let role = IAMRoleDefinition(
                name: "restarter", ownerType: .organization, ownerID: UUID(), cedarText: "",
                actions: ["vm:read", "vm:start"])
            let roleID = UUID()
            role.id = roleID
            role.cedarText = RoleDescriptor.canonicalPermitText(id: roleID, actions: role.actions)
            try await role.create(on: fixture.app.db)
            try await sql.raw(
                "UPDATE policies SET custom_role_id = \(bind: roleID), permissions = '{}' WHERE id = \(bind: id)"
            ).run()
            let extended = try await usage(id)
            #expect(!extended.enoughHistory && extended.unused.isEmpty && extended.actions.count == 2)
            try await sql.raw(
                "UPDATE iam_roles SET updated_at = now() - INTERVAL '91 days' WHERE id = \(bind: roleID)"
            ).run()
            #expect(try await usage(id).unused == ["vm:start"])

            let hidden = try await fixture.send(.GET, "/api/policies/\(id)/usage", as: fixture.token)
            #expect(hidden.status == .notFound)
        }
    }

    @Test(
        "Leaving out what nobody used keeps what was",
        arguments: [
            (["viewer"], ["vm:read"], ["vm:read"]),
            (["vm:read", "vm:stop"], ["vm:read", "vm:stop"], ["vm:read", "vm:stop"]),
            (["vm:operator", "volume:read"], ["volume:read"], ["volume:read"]),
            // It includes a permission of its own for this since #2004.
            (["org:update"], ["org:readAuditLog"], ["org:readAuditLog"]),
            (["org:update"], ["org:readAuditLog", "org:update"], ["org:update"]),
            (["vm:read"], ["vm:stop"], []), (["vm:gone"], [], []),
        ] as [([String], Set<String>, [String])])
    func reduced(permissions: [String], used: Set<String>, expected: [String]) {
        #expect(PolicyUsage.reduce(permissions, toUsed: used) == expected)
        #expect(PolicyUsage.reduce(["vm:viewer"], toUsed: PolicyPermission("vm:viewer").actions) == ["vm:viewer"])
    }
}
