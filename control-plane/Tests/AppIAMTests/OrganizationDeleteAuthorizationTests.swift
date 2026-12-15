import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// `DELETE /api/organizations/:id` asks the evaluator about `org:delete`, not
/// `org:update` (STR-370).
///
/// Every case here is a principal who could administer the organization in
/// general, so a refusal can only come from the delete-specific restriction
/// that the old `org:update` gate never consulted. The decision log is checked
/// too: a successful decision about the wrong action must not satisfy them.
@Suite("Organization Delete Authorization", .serialized, .postgresFixture)
final class OrganizationDeleteAuthorizationTests {

    private func withApp(_ test: (Application) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            app.iamDecisionLogConfig.recordDecisions = true
            try await test(app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private struct Fixture {
        let organization: Organization
        let admin: User
    }

    /// A deletable organization — no projects, so no workload or foreign-key
    /// refusal stands in front of the authorization — and an admin of it.
    private func fixture(_ app: Application, prefix: String, orgName: String? = nil) async throws -> Fixture {
        let builder = TestDataBuilder(db: app.db)
        let organization = try await builder.createOrganization(name: orgName ?? "\(prefix) Org")
        let admin = try await builder.createUser(username: "\(prefix)-admin", email: "\(prefix)-admin@example.com")
        try await builder.addUserToOrganization(user: admin, organization: organization, role: "admin")
        return Fixture(organization: organization, admin: admin)
    }

    private func delete(
        _ app: Application, _ organization: Organization, token: String
    ) async throws -> HTTPStatus {
        var status: HTTPStatus = .internalServerError
        try await app.test(.DELETE, "/api/organizations/\(try organization.requireID())") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
        } afterResponse: { res in
            status = res.status
        }
        return status
    }

    private func rebuildPolicySet(_ app: Application) async throws {
        let version = try await PolicySetVersionService.current(on: app.db)
        await app.cedarPolicySet.rebuild(version: version, on: app.db)
    }

    /// The decisions recorded about the organization node, flushed out of the
    /// batching recorder first.
    private func decisions(_ app: Application, on organization: Organization) async throws -> [IAMDecisionLog] {
        await app.iamDecisionRecorder.flush()
        return try await IAMDecisionLog.query(on: app.db)
            .filter(\.$nodeID == (try organization.requireID()))
            .all()
    }

    @Test("A credential restricted to org:update cannot delete the organization")
    func updateOnlyCredentialIsRefused() async throws {
        try await withApp { app in
            let fx = try await fixture(app, prefix: "update-only")
            let token = try await fx.admin.generateAPIKey(
                on: app.db, name: "update-only",
                restriction: try CredentialRestriction.validated(
                    actions: ["org:read", "org:update"], nodeType: nil, nodeID: nil))

            #expect(try await delete(app, fx.organization, token: token) == .forbidden)
            #expect(try await Organization.find(fx.organization.id, on: app.db) != nil)

            let rows = try await decisions(app, on: fx.organization)
            let deny = try #require(rows.first { $0.action == "org:delete" })
            #expect(deny.decision != "allow")
            #expect(deny.tier == CedarCheckDecision.credentialTier)
            // The handler never fell back to asking about the update.
            #expect(!rows.contains { $0.action == "org:update" })
        }
    }

    @Test("A credential that carries org:delete can delete the organization")
    func deleteCarryingCredentialIsAllowed() async throws {
        try await withApp { app in
            let fx = try await fixture(app, prefix: "delete-carrying")
            let token = try await fx.admin.generateAPIKey(
                on: app.db, name: "delete-carrying",
                restriction: try CredentialRestriction.validated(
                    actions: ["org:delete"], nodeType: nil, nodeID: nil))

            #expect(try await delete(app, fx.organization, token: token) == .noContent)
            #expect(try await Organization.find(fx.organization.id, on: app.db) == nil)
        }
    }

    @Test("A guardrail forbidding org:delete stops an admin who may still update")
    func deleteForbidIsHonored() async throws {
        try await withApp { app in
            let fx = try await fixture(app, prefix: "guarded")
            let token = try await fx.admin.generateAPIKey(on: app.db)
            _ = try await GuardrailStore.create(
                name: "no-org-delete", description: nil, effect: nil,
                node: IAMNode(type: .organization, id: try fx.organization.requireID()),
                actions: ["org:delete"], principalMatch: .any, resourceMatch: .any,
                createdBy: nil, on: app.db)
            try await rebuildPolicySet(app)

            #expect(try await delete(app, fx.organization, token: token) == .forbidden)
            #expect(try await Organization.find(fx.organization.id, on: app.db) != nil)

            // Only the delete is ceilinged: the same admin still updates.
            try await app.test(.PUT, "/api/organizations/\(try fx.organization.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["description": "still editable"])
            } afterResponse: { res in
                #expect(res.status == .ok, "\(res.status): \(res.body.string)")
            }

            let rows = try await decisions(app, on: fx.organization)
            let deny = try #require(rows.first { $0.action == "org:delete" })
            #expect(deny.decision != "allow")
            #expect(rows.contains { $0.action == "org:update" && $0.decision == "allow" })
        }
    }

    @Test("An ordinary org admin deletes the organization on an org:delete decision")
    func ordinaryAdminIsAllowed() async throws {
        try await withApp { app in
            let fx = try await fixture(app, prefix: "plain-admin")
            let token = try await fx.admin.generateAPIKey(on: app.db)

            #expect(try await delete(app, fx.organization, token: token) == .noContent)
            #expect(try await Organization.find(fx.organization.id, on: app.db) == nil)

            let rows = try await decisions(app, on: fx.organization)
            #expect(rows.contains { $0.action == "org:delete" && $0.decision == "allow" })
            #expect(!rows.contains { $0.action == "org:update" })
        }
    }

    @Test("A member without a binding is refused")
    func bareMemberIsRefused() async throws {
        try await withApp { app in
            let fx = try await fixture(app, prefix: "bare")
            let builder = TestDataBuilder(db: app.db)
            let member = try await builder.createUser(username: "bare-member", email: "bare-member@example.com")
            try await builder.addUserToOrganization(user: member, organization: fx.organization, role: "member")
            let token = try await member.generateAPIKey(on: app.db)

            #expect(try await delete(app, fx.organization, token: token) == .forbidden)
            #expect(try await Organization.find(fx.organization.id, on: app.db) != nil)
        }
    }

    @Test("The default organization is still refused to an authorized admin")
    func defaultOrganizationIsStillRefused() async throws {
        try await withApp { app in
            let existing = try await Organization.query(on: app.db)
                .filter(\.$name == "Default Organization")
                .first()
            let organization: Organization
            let admin: User
            if let existing {
                let builder = TestDataBuilder(db: app.db)
                organization = existing
                admin = try await builder.createUser(username: "default-admin", email: "default-admin@example.com")
                try await builder.addUserToOrganization(user: admin, organization: existing, role: "admin")
            } else {
                let fx = try await fixture(app, prefix: "default", orgName: "Default Organization")
                organization = fx.organization
                admin = fx.admin
            }
            let token = try await admin.generateAPIKey(on: app.db)

            #expect(try await delete(app, organization, token: token) == .badRequest)
            #expect(try await Organization.find(organization.id, on: app.db) != nil)
        }
    }

    @Test("An organization with workloads is still refused to an authorized admin")
    func workloadRefusalStillApplies() async throws {
        try await withApp { app in
            let fx = try await fixture(app, prefix: "workload")
            let builder = TestDataBuilder(db: app.db)
            let project = try await builder.createProject(
                name: "Busy Project", description: "Has a VM", organization: fx.organization)
            let vm = try await builder.createVM(name: "busy-vm", project: project)
            let token = try await fx.admin.generateAPIKey(on: app.db)

            #expect(try await delete(app, fx.organization, token: token) == .conflict)
            #expect(try await Organization.find(fx.organization.id, on: app.db) != nil)
            #expect(try await VM.find(vm.id, on: app.db) != nil)
        }
    }
}
