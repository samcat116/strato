import AppTestSupport
import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import App

/// A block can shut its own place's policy administration to everyone but its
/// author. The admins above that place must still be able to see and remove it
/// (#1946), and nobody else.
@Suite("Blocks that lock admins out", .serialized, .postgresFixture)
struct RuleAdministrationTests {

    private struct Fixture {
        let app: Application
        let organization: Organization
        let project: Project
        /// Administers the project and nothing else.
        let author: User
        let authorToken: String
        let organizationAdminToken: String
        let systemAdminToken: String
        /// Administers a project beside the author's.
        let neighborToken: String

        func send(
            _ method: HTTPMethod, _ path: String = "", _ body: [String: Any]? = nil, token: String
        ) async throws -> TestingHTTPResponse {
            try await app.send(method, "/api/policies\(path)", json: body, token: token)
        }

        func status(
            _ method: HTTPMethod, _ id: UUID, _ body: [String: Any]? = nil, token: String
        ) async throws -> HTTPStatus {
            try await send(method, "/\(id)", body, token: token).status
        }

        /// Blocks everything beneath the node to everyone but `author`.
        func lockOut(at node: IAMNode, author: User, token: String) async throws -> UUID {
            let response = try await send(
                .POST, "",
                [
                    "name": "mine", "effect": "block", "permissions": ["*"], "everyone": true,
                    "except": [["type": "user", "id": author.requireID().uuidString]],
                    "where": [["type": node.type.rawValue, "id": node.id.uuidString]],
                ], token: token)
            try #require(response.status == .created, "\(response.body.string)")
            return try response.content.decode(AccessPolicyController.Policy.self).id
        }

        /// The policies of the node that this credential gets to see.
        func listed(at node: IAMNode, token: String) async throws -> [UUID] {
            let response = try await send(.GET, "?where=\(node.type.rawValue)/\(node.id)", token: token)
            guard response.status == .ok else { return [] }
            return try response.content.decode(PagedResponse<AccessPolicyController.Policy>.self).items.map(\.id)
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Lockout")
            let project = try await builder.createProject(name: "A", description: "", organization: organization)
            let beside = try await builder.createProject(name: "B", description: "", organization: organization)
            func member(_ name: String, administering project: Project?) async throws -> User {
                let user = try await builder.createUser(username: name, email: "\(name)@example.com")
                try await builder.addUserToOrganization(
                    user: user, organization: organization, role: project == nil ? "admin" : "member")
                if let project {
                    try await RoleBindingService.grant(
                        principalType: .user, principalID: user.requireID(), role: .admin,
                        nodeType: .project, nodeID: project.requireID(), createdBy: nil, on: app.db)
                }
                return user
            }
            let author = try await member("author", administering: project)
            let system = try await builder.createUser(
                username: "system", email: "system@example.com", isSystemAdmin: true)
            try await test(
                Fixture(
                    app: app, organization: organization, project: project, author: author,
                    authorToken: author.generateAPIKey(on: app.db),
                    organizationAdminToken: member("org-admin", administering: nil).generateAPIKey(on: app.db),
                    systemAdminToken: system.generateAPIKey(on: app.db),
                    neighborToken: member("neighbor", administering: beside).generateAPIKey(on: app.db)))
        }
    }

    @Test("An organization admin changes and removes a project's block that shuts them out")
    func organizationAdminRecovers() async throws {
        try await withFixture { fixture in
            let node = IAMNode(type: .project, id: try fixture.project.requireID())
            let id = try await fixture.lockOut(at: node, author: fixture.author, token: fixture.authorToken)
            let admin = fixture.organizationAdminToken

            // The block works: a new policy there is out of the organization admin's reach.
            let blocked = try await fixture.send(
                .POST, "",
                [
                    "name": "other", "effect": "block", "permissions": ["vm:delete"], "everyone": true,
                    "where": [["type": "project", "id": node.id.uuidString]],
                ], token: admin)
            #expect(blocked.status == .forbidden, "\(blocked.body.string)")

            #expect(try await fixture.listed(at: node, token: fixture.neighborToken).isEmpty)
            #expect(try await fixture.status(.DELETE, id, token: fixture.neighborToken) == .notFound)

            #expect(try await fixture.listed(at: node, token: admin).contains(id))
            #expect(
                try await fixture.status(
                    .PATCH, id, ["revision": 1, "permissions": ["vm:*", "iam:*"]], token: admin) == .ok)
            #expect(
                try await fixture.status(
                    .PATCH, id, ["revision": 2, "permissions": ["*"]], token: fixture.authorToken) == .ok)
            #expect(try await fixture.status(.DELETE, id, token: admin) == .noContent)
        }
    }

    @Test("A limited credential of an admin above recovers only what it covers")
    func scopedOrganizationAdminRecovers() async throws {
        try await withFixture { fixture in
            let node = IAMNode(type: .project, id: try fixture.project.requireID())
            let id = try await fixture.lockOut(at: node, author: fixture.author, token: fixture.authorToken)
            let db = fixture.app.db
            func user(_ name: String) async throws -> User {
                try #require(await User.query(on: db).filter(\.$username == name).first())
            }
            let admin = try await user("org-admin")
            let sibling = try #require(await Project.query(on: db).filter(\.$name == "B").first())
            func token(_ user: User, name: String, actions: [String], scope: IAMNode) async throws -> String {
                try await user.generateAPIKey(
                    on: db, name: name,
                    restriction: CredentialRestriction.validated(
                        actions: actions, nodeType: scope.type.rawValue, nodeID: scope.id))
            }
            let both = ["iam:setPolicy", "iam:readPolicy"]
            let reader = try await token(admin, name: "read", actions: ["iam:readPolicy"], scope: node)
            let writer = try await token(admin, name: "write", actions: both, scope: node)
            let wrongScope = try await token(
                admin, name: "sibling", actions: both, scope: IAMNode(type: .project, id: sibling.requireID()))
            let wrongPrincipal = try await token(
                user("neighbor"), name: "no-authority", actions: both, scope: node)

            #expect(try await fixture.listed(at: node, token: reader).contains(id))
            #expect(try await fixture.status(.GET, id, token: reader) == .ok)
            #expect(try await fixture.status(.DELETE, id, token: reader) == .forbidden)
            for refused in [wrongScope, wrongPrincipal] {
                #expect(try await !fixture.listed(at: node, token: refused).contains(id))
                #expect(try await fixture.status(.DELETE, id, token: refused) == .notFound)
            }
            #expect(try await fixture.status(.DELETE, id, token: writer) == .noContent)
        }
    }

    @Test("A system admin removes an organization's block that shuts them out")
    func systemAdminRecovers() async throws {
        try await withFixture { fixture in
            let node = IAMNode(type: .organization, id: try fixture.organization.requireID())
            let owner = try #require(
                await User.query(on: fixture.app.db).filter(\.$username == "org-admin").first())
            let id = try await fixture.lockOut(at: node, author: owner, token: fixture.organizationAdminToken)

            #expect(try await fixture.listed(at: node, token: fixture.authorToken).isEmpty)
            #expect(try await fixture.status(.DELETE, id, token: fixture.authorToken) == .notFound)
            #expect(try await fixture.listed(at: node, token: fixture.systemAdminToken).contains(id))
            let system = try #require(
                await User.query(on: fixture.app.db).filter(\.$username == "system").first())
            let platformToken = try await system.generateAPIKey(
                on: fixture.app.db, name: "platform-recovery",
                restriction: CredentialRestriction.validated(
                    actions: ["platform:manageRules"], nodeType: nil, nodeID: nil))
            #expect(try await fixture.listed(at: node, token: platformToken).contains(id))
            #expect(try await fixture.status(.DELETE, id, token: platformToken) == .noContent)
        }
    }
}
