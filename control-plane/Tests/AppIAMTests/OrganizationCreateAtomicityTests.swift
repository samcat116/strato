import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// Organization create commits its whole bootstrap or nothing (STR-374).
///
/// Each bootstrap table gets a failure injected through a PostgreSQL trigger,
/// and each failure must leave no organization, membership, binding, claim,
/// project, security group or site behind, and must leave the name free for a
/// retry. The ownerless-organization audit finds what the old shape left.
@Suite("Organization Create Atomicity", .serialized, .postgresFixture)
final class OrganizationCreateAtomicityTests {

    private func withApp(
        trustDomains: Bool = false, _ test: (Application) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            if trustDomains {
                app.controlPlaneConfiguration = try await ControlPlaneConfiguration.load(
                    environmentVariables: ["SPIRE_ORG_TRUST_DOMAINS_ENABLED": "true"], for: .testing)
            }
            try await test(app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private func createOrganization(
        _ app: Application, name: String, token: String
    ) async throws -> (status: HTTPStatus, id: UUID?) {
        var result: (HTTPStatus, UUID?) = (.internalServerError, nil)
        try await app.test(.POST, "/api/organizations") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            try req.content.encode(CreateOrganizationRequest(name: name, description: "d"))
        } afterResponse: { res in
            result = (res.status, res.status == .ok ? try res.content.decode(OrganizationResponse.self).id : nil)
        }
        return result
    }

    /// Row counts of every table the bootstrap writes.
    private func counts(_ app: Application) async throws -> [String: Int] {
        let sql = try #require(app.db as? any SQLDatabase)
        var counts: [String: Int] = [:]
        for table in Self.bootstrapTables {
            counts[table] = try await sql.raw("SELECT count(*)::int AS n FROM \(ident: table)")
                .first(decodingColumn: "n", as: Int.self)
        }
        return counts
    }

    private static let bootstrapTables = [
        "organizations", "user_organizations", "role_bindings", "org_trust_domains", "projects",
        "security_groups", "security_group_rules", "sites",
    ]

    /// Makes every insert into `table` fail until `dropFailure` runs.
    private func injectFailure(_ app: Application, on table: String) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        try await sql.raw(
            """
            CREATE OR REPLACE FUNCTION fail_bootstrap_insert() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                RAISE EXCEPTION 'injected bootstrap failure';
            END $$
            """
        ).run()
        try await sql.raw(
            """
            CREATE TRIGGER fail_bootstrap_insert BEFORE INSERT ON \(ident: table)
            FOR EACH ROW EXECUTE FUNCTION fail_bootstrap_insert()
            """
        ).run()
    }

    private func dropFailure(_ app: Application, on table: String) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        try await sql.raw("DROP TRIGGER fail_bootstrap_insert ON \(ident: table)").run()
    }

    private func makeCreator(_ app: Application, _ username: String) async throws -> (User, String) {
        let user = try await TestDataBuilder(db: app.db).createUser(
            username: username, email: "\(username)@example.com")
        return (user, try await user.generateAPIKey(on: app.db))
    }

    @Test("A successful create commits the whole bootstrap")
    func successfulBootstrapIsComplete() async throws {
        for trustDomains in [false, true] {
            try await withApp(trustDomains: trustDomains) { app in
                let (user, token) = try await makeCreator(app, "org-boot-ok")
                let created = try await createOrganization(app, name: "Bootstrapped", token: token)
                #expect(created.status == .ok)
                let organizationID = try #require(created.id)
                let userID = try user.requireID()

                #expect(
                    try await UserOrganization.query(on: app.db)
                        .filter(\.$organization.$id == organizationID).filter(\.$user.$id == userID).count() == 1)
                let orgBindings = try await RoleBindingService.activeBindings(
                    nodeType: .organization, nodeID: organizationID, on: app.db)
                #expect(
                    orgBindings.contains { $0.principalID == userID && $0.roleID == IAMRole.admin.seededID })
                let project = try #require(
                    try await Project.query(on: app.db).filter(\.$organization.$id == organizationID).first())
                #expect(project.path == "/\(organizationID)/\(try project.requireID())")
                let projectBindings = try await RoleBindingService.activeBindings(
                    nodeType: .project, nodeID: try project.requireID(), on: app.db)
                #expect(projectBindings.contains { $0.principalID == userID })
                #expect(
                    try await SecurityGroup.query(on: app.db)
                        .filter(\.$project.$id == (try project.requireID())).filter(\.$isDefault == true)
                        .count() == 1)
                #expect(try await Site.query(on: app.db).filter(\.$organization.$id == organizationID).count() == 1)
                #expect(
                    try await OrgTrustDomain.query(on: app.db).filter(\.$organizationID == organizationID).count()
                        == (trustDomains ? 1 : 0))
                #expect(try await User.find(userID, on: app.db)?.currentOrganizationId == organizationID)
                #expect(
                    try await OrganizationOwnershipAudit.organizationsWithoutAdmin(on: app.db)
                        .contains { $0.organizationID == organizationID } == false)
            }
        }
    }

    @Test(
        "A failure at any bootstrap step leaves nothing behind, and the name can be retried",
        arguments: [
            ("user_organizations", false), ("role_bindings", false), ("org_trust_domains", true),
            ("projects", false), ("security_groups", false), ("sites", false),
        ])
    func failedBootstrapLeavesNothing(table: String, trustDomains: Bool) async throws {
        try await withApp(trustDomains: trustDomains) { app in
            let (user, token) = try await makeCreator(app, "org-boot-fail")
            let before = try await counts(app)

            try await injectFailure(app, on: table)
            let failed = try await createOrganization(app, name: "Retried", token: token)
            #expect(failed.status == .internalServerError)
            #expect(try await counts(app) == before)
            #expect(try await Organization.query(on: app.db).filter(\.$name == "Retried").count() == 0)
            #expect(try await User.find(user.id, on: app.db)?.currentOrganizationId == nil)

            try await dropFailure(app, on: table)
            let retried = try await createOrganization(app, name: "Retried", token: token)
            #expect(retried.status == .ok)
            #expect(try await Organization.query(on: app.db).filter(\.$name == "Retried").count() == 1)
        }
    }

    @Test("The audit lists organizations with no admin binding and changes nothing")
    func ownerlessOrganizationsAreReported() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            // The shape a pre-STR-374 failed bootstrap left: an organization row alone.
            let orphan = try await builder.createOrganization(name: "Orphaned")
            let owned = try await builder.createOrganization(name: "Owned")
            let admin = try await builder.createUser(username: "owned-admin", email: "owned-admin@example.com")
            try await builder.addUserToOrganization(user: admin, organization: owned, role: "admin")
            let bindingsBefore = try await RoleBinding.query(on: app.db).count()

            let findings = try await OrganizationOwnershipAudit.organizationsWithoutAdmin(on: app.db)
            #expect(findings.contains(.init(organizationID: try orphan.requireID(), name: "Orphaned", memberCount: 0)))
            #expect(!findings.contains { $0.organizationID == owned.id })

            var input = CommandInput(arguments: ["find-ownerless-organizations"])
            let signature = try FindOwnerlessOrganizationsCommand.Signature(from: &input)
            let console = CaptureConsole()
            var context = CommandContext(console: console, input: input)
            context.application = app
            try await FindOwnerlessOrganizationsCommand().run(using: context, signature: signature)
            #expect(console.lines.joined(separator: "\n").contains(try orphan.requireID().uuidString))
            #expect(try await RoleBinding.query(on: app.db).count() == bindingsBefore)
        }
    }
}
