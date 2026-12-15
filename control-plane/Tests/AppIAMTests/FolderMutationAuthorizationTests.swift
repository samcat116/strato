import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// Folder create, update, move and delete decide their own `folder:*` action,
/// not `org:update` (the folder half of STR-370).
///
/// The scope is unchanged: the action is still decided at the organization, so
/// a grant on one folder does not let its holder restructure the tree. It is
/// also decided on the folder being changed, so a ceiling on part of the tree
/// is consulted.
@Suite("Folder Mutation Authorization", .serialized, .postgresFixture)
final class FolderMutationAuthorizationTests {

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
        let parent: OrganizationalUnit
        let child: OrganizationalUnit
        let sibling: OrganizationalUnit
        let admin: User
    }

    /// Platform
    /// ├── Child
    /// Sibling
    private func makeFixture(_ app: Application, prefix: String) async throws -> Fixture {
        let builder = TestDataBuilder(db: app.db)
        let organization = try await builder.createOrganization(name: "\(prefix) Org")
        let parent = try await builder.createOU(name: "Platform", description: "d", organization: organization)
        let child = try await builder.createOU(
            name: "Child", description: "d", organization: organization, parentOU: parent)
        let sibling = try await builder.createOU(name: "Sibling", description: "d", organization: organization)
        let admin = try await builder.createUser(username: "\(prefix)-admin", email: "\(prefix)-admin@example.com")
        try await builder.addUserToOrganization(user: admin, organization: organization, role: "admin")
        return Fixture(organization: organization, parent: parent, child: child, sibling: sibling, admin: admin)
    }

    private func base(_ fixture: Fixture) throws -> String {
        "/api/organizations/\(try fixture.organization.requireID())/ous"
    }

    private func send(
        _ app: Application, _ method: HTTPMethod, _ path: String, token: String,
        body: [String: String]? = nil
    ) async throws -> HTTPStatus {
        var status: HTTPStatus = .internalServerError
        try await app.test(method, path) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            if let body { try req.content.encode(body) }
        } afterResponse: { res in
            status = res.status
        }
        return status
    }

    private func rebuildPolicySet(_ app: Application) async throws {
        let version = try await PolicySetVersionService.current(on: app.db)
        await app.cedarPolicySet.rebuild(version: version, on: app.db)
    }

    @Test("A credential restricted to org:update can no longer change folders")
    func orgUpdateCredentialIsRefused() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "fold-update-only")
            let token = try await fixture.admin.generateAPIKey(
                on: app.db, name: "update-only",
                restriction: try CredentialRestriction.validated(
                    actions: ["org:read", "org:update", "folder:read"], nodeType: nil, nodeID: nil))
            let child = "\(try base(fixture))/\(try fixture.child.requireID())"

            #expect(
                try await send(app, .POST, try base(fixture), token: token, body: ["name": "New", "description": "d"])
                    == .forbidden)
            #expect(try await send(app, .PUT, child, token: token, body: ["name": "Renamed"]) == .forbidden)
            #expect(try await send(app, .DELETE, child, token: token) == .forbidden)
            #expect(try await OrganizationalUnit.find(fixture.child.id, on: app.db)?.name == "Child")

            await app.iamDecisionRecorder.flush()
            let actions = Set(
                try await IAMDecisionLog.query(on: app.db)
                    .filter(\.$nodeID == (try fixture.organization.requireID()))
                    .all()
                    .compactMap(\.action))
            #expect(actions.isSuperset(of: ["folder:create", "folder:update", "folder:delete"]))
            #expect(!actions.contains("org:update"))
        }
    }

    @Test("A guardrail forbidding folder:delete on one folder protects it and nothing else")
    func folderScopedDeleteForbidIsHonored() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "fold-guarded")
            let token = try await fixture.admin.generateAPIKey(on: app.db)
            _ = try await GuardrailStore.create(
                name: "keep-platform", description: nil, effect: nil,
                node: IAMNode(type: .organizationalUnit, id: try fixture.parent.requireID()),
                actions: ["folder:delete", "folder:create"], principalMatch: .any, resourceMatch: .any,
                createdBy: nil, on: app.db)
            try await rebuildPolicySet(app)

            let child = "\(try base(fixture))/\(try fixture.child.requireID())"
            #expect(try await send(app, .DELETE, child, token: token) == .forbidden)
            #expect(try await OrganizationalUnit.find(fixture.child.id, on: app.db) != nil)

            // The ceiling also covers placing a folder under Platform, by create
            // or by move.
            let platform = "\(try base(fixture))/\(try fixture.parent.requireID())"
            #expect(
                try await send(
                    app, .POST, "\(platform)/ous", token: token, body: ["name": "Nested", "description": "d"])
                    == .forbidden)
            let sibling = "\(try base(fixture))/\(try fixture.sibling.requireID())"
            #expect(
                try await send(
                    app, .POST, "\(sibling)/move", token: token,
                    body: ["newParentOuId": try fixture.parent.requireID().uuidString]) == .forbidden)

            // Outside it, the same admin still does all of that.
            #expect(try await send(app, .PUT, child, token: token, body: ["name": "Renamed"]) == .ok)
            #expect(
                try await send(
                    app, .POST, "\(sibling)/ous", token: token, body: ["name": "Nested", "description": "d"]) == .ok)
            let fresh = try await TestDataBuilder(db: app.db).createOU(
                name: "Disposable", description: "d", organization: fixture.organization)
            #expect(
                try await send(app, .DELETE, "\(try base(fixture))/\(try fresh.requireID())", token: token)
                    == .noContent)
        }
    }

    @Test("An admin role on a folder alone does not let its holder change the folder tree")
    func folderAdminIsNotBroadened() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "fold-delegate")
            let builder = TestDataBuilder(db: app.db)
            let delegate = try await builder.createUser(username: "fold-delegate", email: "fold-delegate@example.com")
            try await builder.addUserToOrganization(user: delegate, organization: fixture.organization, role: "member")
            try await RoleBindingService.grant(
                principalType: .user, principalID: try delegate.requireID(), role: .admin,
                nodeType: .organizationalUnit, nodeID: try fixture.parent.requireID(), createdBy: nil, on: app.db)
            let token = try await delegate.generateAPIKey(on: app.db)

            let child = "\(try base(fixture))/\(try fixture.child.requireID())"
            #expect(try await send(app, .PUT, child, token: token, body: ["name": "Renamed"]) == .forbidden)
            #expect(try await send(app, .DELETE, child, token: token) == .forbidden)
            let platform = "\(try base(fixture))/\(try fixture.parent.requireID())"
            #expect(
                try await send(
                    app, .POST, "\(platform)/ous", token: token, body: ["name": "Nested", "description": "d"])
                    == .forbidden)
            #expect(try await OrganizationalUnit.find(fixture.child.id, on: app.db)?.name == "Child")
        }
    }
}
