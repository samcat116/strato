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
/// The action is decided on the folder being changed and nowhere above it, so a
/// role on one folder is enough to change that folder and what is in it, and a
/// ceiling on part of the tree is consulted. A move is also decided on the place
/// the folder leaves and the place it goes.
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
                    .filter(\.$nodeID ~~ [try fixture.organization.requireID(), try fixture.child.requireID()])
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

    /// A member of the organization whose only role is admin of Platform.
    private func platformAdmin(_ app: Application, _ fixture: Fixture, name: String) async throws -> User {
        let builder = TestDataBuilder(db: app.db)
        let delegate = try await builder.createUser(username: name, email: "\(name)@example.com")
        try await builder.addUserToOrganization(user: delegate, organization: fixture.organization, role: "member")
        try await grantAdmin(delegate, on: fixture.parent, app)
        return delegate
    }

    private func grantAdmin(_ user: User, on folder: OrganizationalUnit, _ app: Application) async throws {
        try await RoleBindingService.grant(
            principalType: .user, principalID: try user.requireID(), role: .admin,
            nodeType: .organizationalUnit, nodeID: try folder.requireID(), createdBy: nil, on: app.db)
    }

    @Test("A folder's admin changes it and what is in it without a role on the organization")
    func folderAdminChangesTheirFolder() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "fold-delegate")
            let token = try await platformAdmin(app, fixture, name: "fold-delegate").generateAPIKey(on: app.db)
            let base = try base(fixture)
            let platform = "\(base)/\(try fixture.parent.requireID())"
            let child = "\(base)/\(try fixture.child.requireID())"
            let sibling = "\(base)/\(try fixture.sibling.requireID())"
            let nested = ["name": "Nested", "description": "d"]

            #expect(try await send(app, .PUT, platform, token: token, body: ["name": "Renamed"]) == .ok)
            #expect(try await send(app, .POST, "\(platform)/ous", token: token, body: nested) == .ok)
            let viaParentID = [
                "name": "Second", "description": "d", "parentOuId": try fixture.parent.requireID().uuidString,
            ]
            #expect(try await send(app, .POST, base, token: token, body: viaParentID) == .ok)
            #expect(try await send(app, .DELETE, platform, token: token) == .conflict)
            #expect(try await send(app, .DELETE, child, token: token) == .noContent)

            // Neither the top level nor another folder is theirs.
            #expect(try await send(app, .POST, base, token: token, body: nested) == .forbidden)
            #expect(try await send(app, .PUT, sibling, token: token, body: ["name": "Mine"]) == .forbidden)
            #expect(try await send(app, .POST, "\(sibling)/ous", token: token, body: nested) == .forbidden)
            #expect(try await send(app, .DELETE, sibling, token: token) == .forbidden)
        }
    }

    @Test("A move needs a role on the folder, on the place it leaves, and on the place it goes")
    func moveIsDecidedAtBothEnds() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "fold-move")
            let delegate = try await platformAdmin(app, fixture, name: "fold-mover")
            let token = try await delegate.generateAPIKey(on: app.db)
            let base = try base(fixture)
            let toSibling = ["newParentOuId": try fixture.sibling.requireID().uuidString]
            let moveChild = "\(base)/\(try fixture.child.requireID())/move"
            let movePlatform = "\(base)/\(try fixture.parent.requireID())/move"

            // No role where it would go: another folder, or the top level.
            #expect(try await send(app, .POST, moveChild, token: token, body: toSibling) == .forbidden)
            #expect(try await send(app, .POST, moveChild, token: token, body: [:]) == .forbidden)

            // With a role there, a folder inside Platform can go. Platform itself
            // can't: the top level it would leave belongs to the organization.
            try await grantAdmin(delegate, on: fixture.sibling, app)
            #expect(try await send(app, .POST, movePlatform, token: token, body: toSibling) == .forbidden)
            #expect(try await send(app, .POST, moveChild, token: token, body: toSibling) == .ok)
            #expect(
                try await OrganizationalUnit.find(fixture.child.id, on: app.db)?.$parentOU.id == fixture.sibling.id)
        }
    }

    @Test("A folder's admin can't move it out from under a guardrail set above them")
    func moveDoesNotEscapeTheParent() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "fold-escape")
            let builder = TestDataBuilder(db: app.db)
            let delegate = try await builder.createUser(username: "fold-escape", email: "fold-escape@example.com")
            try await builder.addUserToOrganization(user: delegate, organization: fixture.organization, role: "member")
            try await grantAdmin(delegate, on: fixture.child, app)
            try await grantAdmin(delegate, on: fixture.sibling, app)
            let token = try await delegate.generateAPIKey(on: app.db)

            let move = "\(try base(fixture))/\(try fixture.child.requireID())/move"
            let toSibling = ["newParentOuId": try fixture.sibling.requireID().uuidString]
            #expect(try await send(app, .POST, move, token: token, body: toSibling) == .forbidden)
            #expect(try await OrganizationalUnit.find(fixture.child.id, on: app.db)?.$parentOU.id == fixture.parent.id)
        }
    }

    @Test("A move asks at every place the folder leaves, not only the nearest")
    func moveDoesNotEscapeFurtherUp() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "fold-exit")
            let builder = TestDataBuilder(db: app.db)
            // Platform > Child > Inner > Leaf, with an admin of Inner and Sibling.
            let inner = try await builder.createOU(
                name: "Inner", description: "", organization: fixture.organization, parentOU: fixture.child)
            let leaf = try await builder.createOU(
                name: "Leaf", description: "", organization: fixture.organization, parentOU: inner)
            let delegate = try await builder.createUser(username: "fold-exit", email: "fold-exit@example.com")
            try await builder.addUserToOrganization(user: delegate, organization: fixture.organization, role: "member")
            try await grantAdmin(delegate, on: inner, app)
            try await grantAdmin(delegate, on: fixture.sibling, app)
            let token = try await delegate.generateAPIKey(on: app.db)

            let move = "\(try base(fixture))/\(try leaf.requireID())/move"
            let toSibling = ["newParentOuId": try fixture.sibling.requireID().uuidString]
            #expect(try await send(app, .POST, move, token: token, body: toSibling) == .forbidden)
            try await grantAdmin(delegate, on: fixture.child, app)
            #expect(try await send(app, .POST, move, token: token, body: toSibling) == .forbidden)
            #expect(try await OrganizationalUnit.find(leaf.id, on: app.db)?.$parentOU.id == inner.id)

            // Staying below Platform leaves nothing of it, so its admin isn't needed.
            let toChild = ["newParentOuId": try fixture.child.requireID().uuidString]
            #expect(try await send(app, .POST, move, token: token, body: toChild) == .ok)

            // And the tree must still be the one that was asked about.
            let child = IAMNode(type: .organizationalUnit, id: try fixture.child.requireID())
            let outdated = FolderTreeService.Route(from: [child], to: [])
            await #expect(throws: Abort.self) {
                _ = try await FolderTreeService.move(
                    folderID: leaf.requireID(), organizationID: fixture.organization.requireID(),
                    under: fixture.sibling.requireID(), checked: outdated, on: app.db)
            }
        }
    }

    @Test("A stranger can't tell which folder ids exist")
    func strangerLearnsNothing() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "fold-stranger")
            let stranger = try await TestDataBuilder(db: app.db).createUser(
                username: "fold-stranger", email: "fold-stranger@example.com")
            let token = try await stranger.generateAPIKey(on: app.db)

            let base = try base(fixture)
            for id in [try fixture.child.requireID(), UUID()] {
                #expect(try await send(app, .DELETE, "\(base)/\(id)", token: token) == .forbidden)
                let nested = ["name": "Nested", "description": "d", "parentOuId": id.uuidString]
                #expect(try await send(app, .POST, base, token: token, body: nested) == .forbidden)
            }
        }
    }
}
