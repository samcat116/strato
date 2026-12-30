import AppTestSupport
import Fluent
import Foundation
import SQLKit
import Testing
import Vapor

@testable import App

/// Custom roles, guardrails and custom policies go (#2011), but an upgrade never
/// removes one that still decides something.
@Suite("Removing the older rules", .serialized, .postgresFixture)
struct DropOlderRulesTests {
    private static let viewer = "00000000-0000-0000-0000-000000000001"
    private static let editor = "00000000-0000-0000-0000-000000000003"

    /// A database as the versions before left it, the last two changes not made yet.
    private func withOlderDatabase(
        _ test: (Application, any SQLDatabase, ProjectFixture) async throws -> Void
    ) async throws {
        try await withProjectApp(prefix: "older-rules") { app, _, fixture in
            try await DropOlderRules().revert(on: app.db)
            try await DropColumnsOfOlderAccess().revert(on: app.db)
            for name in [DropOlderRules().name, DropColumnsOfOlderAccess().name] {
                try await MigrationLog.query(on: app.db).filter(\.$name == name).delete()
            }
            try await test(app, app.db.requireSQL(), fixture)
        }
    }

    private func upgrade(_ app: Application) async throws {
        try await SchemaMigrator.run(
            on: app, options: .init())
    }

    private func hasColumn(_ table: String, _ column: String, on sql: any SQLDatabase) async throws -> Bool {
        try await sql.raw(
            """
            SELECT 1 FROM information_schema.columns
            WHERE table_schema = current_schema() AND table_name = \(bind: table) AND column_name = \(bind: column)
            """
        ).first() != nil
    }

    private func updateCheck(_ app: Application) async throws -> (lines: [String], blocked: Bool) {
        let console = CaptureConsole()
        var context = CommandContext(console: console, input: CommandInput(arguments: [UpdateCheckCommand.name]))
        context.application = app
        do {
            try await UpdateCheckCommand().run(using: context, signature: .init())
            return (console.lines, false)
        } catch is UpdateCheckCommand.Blocked {
            return (console.lines, true)
        }
    }

    @Test("An upgrade names every rule that is left and changes nothing, until the last one is gone")
    func refusal() async throws {
        try await withOlderDatabase { app, sql, fixture in
            let organization = try fixture.organization.requireID()
            let role = UUID()
            let rules: [(says: String, insert: SQLQueryString, remove: SQLQueryString)] = [
                (
                    "the custom role 'restarter'",
                    """
                    INSERT INTO iam_roles (id, name, owner_type, owner_id, cedar_text, actions, managed)
                    VALUES (\(bind: role), 'restarter', 'organization', \(bind: organization), '', '{vm:restart}', false)
                    """,
                    "DELETE FROM iam_roles WHERE NOT managed"
                ),
                (
                    "the guardrail 'no-deletes'",
                    """
                    INSERT INTO iam_guardrails (id, name, node_type, node_id, effect, actions, principal_match_kind,
                        resource_match_kind, enabled)
                    VALUES (\(bind: UUID()), 'no-deletes', 'organization', \(bind: organization), 'forbid',
                        '{vm:delete}', 'any', 'any', false)
                    """,
                    "DELETE FROM iam_guardrails"
                ),
                (
                    "the custom policy 'written'",
                    """
                    INSERT INTO iam_policies (id, name, owner_type, owner_id, cedar_text, effect, enabled)
                    VALUES (\(bind: UUID()), 'written', 'organization', \(bind: organization),
                        'permit(principal, action, resource);', 'permit', true)
                    """,
                    "DELETE FROM iam_policies"
                ),
                (
                    "the policy 'nights'",
                    """
                    INSERT INTO policies (id, organization_id, name, effect, permissions, everyone, condition, revision,
                        origin, usage_since)
                    VALUES (\(bind: UUID()), \(bind: organization), 'nights', 'block', '{vm:stop}', true,
                        '(context).grants.role.contains(principal)', 1, 'manual', now())
                    """,
                    "DELETE FROM policies WHERE name = 'nights'"
                ),
                (
                    "the sign-in provider 'IdP'",
                    """
                    INSERT INTO oidc_providers (id, organization_id, name, client_id, client_secret, scopes, enabled,
                        default_role_id, role_mappings)
                    VALUES (\(bind: UUID()), \(bind: organization), 'IdP', 'c', 's', '[]', true, \(bind: role), '[]')
                    """,
                    "UPDATE oidc_providers SET default_role_id = NULL"
                ),
            ]
            for rule in rules { try await sql.raw(rule.insert).run() }

            let checked = try await updateCheck(app)
            #expect(checked.blocked)
            for (index, rule) in rules.enumerated() {
                let error = await #expect(throws: DropOlderRules.RulesRemain.self) { try await upgrade(app) }
                #expect(error?.rules.count == rules.count - index, "\(error?.rules ?? [])")
                for left in rules[index...] {
                    #expect(error?.rules.contains { $0.hasPrefix(left.says) } == true, "\(left.says)")
                    if index == 0 { #expect(checked.lines.contains { $0.contains(left.says) }, "\(checked.lines)") }
                }
                #expect(error?.description.contains(DropOlderRules.convertingVersion) == true)
                // Not even the change before it was made, so the older version still starts.
                #expect(try await hasColumn("users", "is_system_admin", on: sql))
                try await sql.raw(rule.remove).run()
            }
            #expect(try await !updateCheck(app).blocked)
            try await upgrade(app)
            #expect(try await !hasColumn("users", "is_system_admin", on: sql))
            #expect(try await !hasColumn("iam_roles", "id", on: sql))
        }
    }

    @Test("A condition that reads the roles is found however it is written")
    func grantsInConditions() throws {
        let reading = [
            "context.grants.role_x.contains(principal)", "(context) . grants.x.contains(principal)",
            #"context["grants"].x.contains(principal)"#, #"context["gr\u{61}nts"].x.contains(principal)"#,
            "context has grants", "resource is VM && !(if true then context else context).grants.x.contains(principal)",
        ]
        for condition in reading {
            #expect(try CedarConditionInspector.reads(attribute: "grants", in: condition), "\(condition)")
        }
        for condition in [#"resource.name == "context.grants""#, "context has newLabels // context.grants\n"] {
            #expect(try !CedarConditionInspector.reads(attribute: "grants", in: condition), "\(condition)")
        }
    }

    @Test("What says a built-in role by its ID says it by name afterwards, and back")
    func rolesByName() async throws {
        try await withOlderDatabase { app, sql, fixture in
            let organization = try fixture.organization.requireID()
            let guest = try await TestDataBuilder(db: app.db).createUser(username: "guest", email: "g@example.com")
            let mappings = """
                [{"claimValue":"ops","roleID":"\(Self.editor.uppercased())"},{"claimValue":"all","roleID":"\(Self.viewer)"}]
                """
            try await sql.raw(
                """
                INSERT INTO oidc_providers (id, organization_id, name, client_id, client_secret, scopes, enabled,
                    default_role_id, role_mappings)
                VALUES (\(bind: UUID()), \(bind: organization), 'IdP', 'c', 's', '[]', true,
                        \(unsafeRaw: "'\(Self.viewer)'"), \(bind: mappings)),
                    (\(bind: UUID()), \(bind: organization), 'Plain', 'c', 's', '[]', true, NULL, '[]')
                """
            ).run()
            try await sql.raw(
                """
                INSERT INTO organization_invitations (id, user_id, organization_id, invited_by, role_id, expires_at)
                VALUES (\(bind: UUID()), \(bind: guest.requireID()), \(bind: organization),
                    \(bind: fixture.user.requireID()), \(unsafeRaw: "'\(Self.editor)'"), now() + INTERVAL '1 day')
                """
            ).run()

            try await upgrade(app)
            func check() async throws {
                let provider = try #require(
                    try await OIDCProvider.query(on: app.db).filter(\.$name == "IdP").first())
                #expect(provider.defaultRole == .viewer)
                #expect(
                    provider.roleMappingsArray == [
                        OIDCRoleMapping(claimValue: "ops", role: .editor),
                        OIDCRoleMapping(claimValue: "all", role: .viewer),
                    ])
                let plain = try #require(
                    try await OIDCProvider.query(on: app.db).filter(\.$name == "Plain").first())
                #expect(plain.defaultRole == nil && plain.roleMappingsArray.isEmpty)
                #expect(try await OrganizationInvitation.query(on: app.db).first()?.role == .editor)
            }
            try await check()

            try await DropOlderRules().revert(on: app.db)
            #expect(try await hasColumn("organization_invitations", "role_id", on: sql))
            try await DropOlderRules().prepare(on: app.db)
            try await check()
        }
    }

    @Test("Access that no policy owned yet is kept, unless its role is gone")
    func accessWithoutPolicy() async throws {
        try await withOlderDatabase { app, sql, fixture in
            let project = try fixture.project.requireID()
            let person = try await TestDataBuilder(db: app.db).createUser(username: "early", email: "e@example.com")
            for role in [IAMRole.editor.seededID, UUID()] {
                try await sql.raw(
                    """
                    INSERT INTO role_bindings (id, principal_type, principal_id, role_id, node_type, node_id)
                    VALUES (\(bind: UUID()), 'user', \(bind: person.requireID()), \(bind: role), 'project',
                        \(bind: project))
                    """
                ).run()
            }
            try await upgrade(app)
            let rows = try await RoleBinding.query(on: app.db).filter(\.$principalID == person.requireID()).all()
            #expect(rows.map(\.roleID) == [IAMRole.editor.seededID])
            try await PolicyLinker.linkBindings(on: app.db, logger: app.logger)
            for (action, expected) in [("vm:create", true), ("iam:setPolicy", false)] {
                #expect(
                    try await WhoCanService.can(
                        principalType: .user, principalID: person.requireID(), action: action,
                        node: IAMNode(type: .project, id: project), app: app, on: app.db) == expected, "\(action)")
            }
        }
    }
}
