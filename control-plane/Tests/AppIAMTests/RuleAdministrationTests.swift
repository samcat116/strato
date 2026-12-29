import AppTestSupport
import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import App

/// A rule can shut its own node's policy administration to everyone but its
/// author. The admins above that node must still be able to see and remove it
/// (#1946), and nobody else.
@Suite("Rules that lock admins out", .serialized, .postgresFixture)
struct RuleAdministrationTests {

    private enum Kind: String, CaseIterable {
        case guardrails, policies
    }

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
            _ method: HTTPMethod, _ path: String, token: String, body: (some Content)? = String?.none
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            try await app.test(method, "/api/iam/\(path)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                if let body { try req.content.encode(body) }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        /// Forbids everything beneath the node to everyone but `author`.
        func lockOut(_ kind: Kind, at node: IAMNode, author: User, token: String) async throws -> UUID {
            let type = node.type == .project ? "Project" : "Organization"
            let text = """
                forbid (principal, action, resource in \(type)::"\(node.id.uuidString.lowercased())")
                unless { principal == User::"\(try author.requireID().uuidString.lowercased())" };
                """
            let response: TestingHTTPResponse
            switch kind {
            case .guardrails:
                response = try await send(
                    .POST, "guardrails", token: token,
                    body: GuardrailController.CreateGuardrailRequest(
                        name: "mine", description: nil, effect: nil, nodeType: node.type.rawValue,
                        nodeId: node.id.uuidString, actions: nil, principalMatch: nil, resourceMatch: nil,
                        cedarText: text, enabled: true))
                try #require(response.status == .created, "\(response.body.string)")
                return try response.content.decode(GuardrailController.GuardrailWriteResponse.self).guardrail.id
            case .policies:
                response = try await send(
                    .POST, "policies", token: token,
                    body: PolicyController.CreatePolicyRequest(
                        name: "mine", description: nil,
                        ownerType: node.type == .project ? .project : .organization, ownerId: node.id,
                        cedarText: text, enabled: true, id: nil))
                try #require(response.status == .created, "\(response.body.string)")
                return try response.content.decode(PolicyController.PolicyDTO.self).id
            }
        }

        func list(_ kind: Kind, at node: IAMNode, token: String) async throws -> HTTPStatus {
            let query =
                kind == .guardrails
                ? "nodeType=\(node.type.rawValue)&nodeId=\(node.id)"
                : "ownerType=\(node.type.rawValue)&ownerId=\(node.id)"
            return try await send(.GET, "\(kind.rawValue)?\(query)", token: token).status
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            app.acceptsOlderRules = true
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

    @Test("An organization admin removes a project's rule that shuts them out", arguments: Kind.allCases)
    private func organizationAdminRecovers(kind: Kind) async throws {
        try await withFixture { fixture in
            let node = IAMNode(type: .project, id: try fixture.project.requireID())
            let id = try await fixture.lockOut(
                kind, at: node, author: fixture.author, token: fixture.authorToken)

            // The rule works: a new one is out of the organization admin's reach.
            let blocked = try await fixture.send(
                .POST, "guardrails", token: fixture.organizationAdminToken,
                body: GuardrailController.CreateGuardrailRequest(
                    name: "other", description: nil, effect: nil, nodeType: "project",
                    nodeId: node.id.uuidString, actions: ["vm:delete"], principalMatch: nil, resourceMatch: nil,
                    cedarText: nil, enabled: true))
            #expect(blocked.status == .forbidden)

            #expect(try await fixture.list(kind, at: node, token: fixture.neighborToken) == .forbidden)
            #expect(
                try await fixture.send(.DELETE, "\(kind.rawValue)/\(id)", token: fixture.neighborToken).status
                    == .forbidden)

            #expect(try await fixture.list(kind, at: node, token: fixture.organizationAdminToken) == .ok)
            #expect(
                try await fixture.send(
                    .PATCH, "\(kind.rawValue)/\(id)", token: fixture.organizationAdminToken,
                    body: ["enabled": false]
                ).status == .ok)
            #expect(
                try await fixture.send(
                    .PATCH, "\(kind.rawValue)/\(id)", token: fixture.authorToken, body: ["enabled": true]
                ).status == .ok)
            #expect(
                try await fixture.send(.DELETE, "\(kind.rawValue)/\(id)", token: fixture.organizationAdminToken)
                    .status == .noContent)
        }
    }

    @Test(
        "Scoped ancestor credentials recover only authorized rules and actions",
        arguments: Kind.allCases)
    private func scopedOrganizationAdminRecovers(kind: Kind) async throws {
        try await withFixture { fixture in
            let node = IAMNode(type: .project, id: try fixture.project.requireID())
            let id = try await fixture.lockOut(
                kind, at: node, author: fixture.author, token: fixture.authorToken)
            let admin = try #require(
                await User.query(on: fixture.app.db).filter(\.$username == "org-admin").first())
            let neighbor = try #require(
                await User.query(on: fixture.app.db).filter(\.$username == "neighbor").first())
            let sibling = try #require(
                await Project.query(on: fixture.app.db).filter(\.$name == "B").first())
            func token(_ user: User, name: String, actions: [String], scope: IAMNode) async throws
                -> String
            {
                try await user.generateAPIKey(
                    on: fixture.app.db, name: name,
                    restriction: CredentialRestriction.validated(
                        actions: actions, nodeType: scope.type.rawValue, nodeID: scope.id))
            }
            let reader = try await token(admin, name: "read", actions: ["iam:readPolicy"], scope: node)
            let writer = try await token(admin, name: "write", actions: ["iam:setPolicy"], scope: node)
            let wrongScope = try await token(
                admin, name: "sibling", actions: ["iam:setPolicy", "iam:readPolicy"],
                scope: IAMNode(type: .project, id: sibling.requireID()))
            let wrongPrincipal = try await token(
                neighbor, name: "no-authority", actions: ["iam:setPolicy", "iam:readPolicy"], scope: node)
            let path = "\(kind.rawValue)/\(id)"

            #expect(try await fixture.list(kind, at: node, token: reader) == .ok)
            #expect(try await fixture.send(.GET, path, token: reader).status == .ok)
            #expect(try await fixture.send(.DELETE, path, token: reader).status == .forbidden)
            for refused in [wrongScope, wrongPrincipal] {
                #expect(try await fixture.list(kind, at: node, token: refused) == .forbidden)
                #expect(try await fixture.send(.DELETE, path, token: refused).status == .forbidden)
            }
            #expect(try await fixture.list(kind, at: node, token: writer) == .forbidden)
            #expect(
                try await fixture.send(.PATCH, path, token: writer, body: ["enabled": false]).status == .ok)
            #expect(
                try await fixture.send(.PATCH, path, token: fixture.authorToken, body: ["enabled": true]).status
                    == .ok)
            #expect(try await fixture.send(.DELETE, path, token: writer).status == .noContent)
        }
    }

    @Test("A system admin removes an organization's rule that shuts them out", arguments: Kind.allCases)
    private func systemAdminRecovers(kind: Kind) async throws {
        try await withFixture { fixture in
            let node = IAMNode(type: .organization, id: try fixture.organization.requireID())
            let owner = try #require(
                await User.query(on: fixture.app.db).filter(\.$username == "org-admin").first())
            let id = try await fixture.lockOut(
                kind, at: node, author: owner, token: fixture.organizationAdminToken)

            #expect(try await fixture.list(kind, at: node, token: fixture.authorToken) == .forbidden)
            #expect(
                try await fixture.send(.DELETE, "\(kind.rawValue)/\(id)", token: fixture.authorToken).status
                    == .forbidden)
            #expect(try await fixture.list(kind, at: node, token: fixture.systemAdminToken) == .ok)
            let system = try #require(
                await User.query(on: fixture.app.db).filter(\.$username == "system").first())
            let platformToken = try await system.generateAPIKey(
                on: fixture.app.db, name: "platform-recovery",
                restriction: CredentialRestriction.validated(
                    actions: ["platform:manageRules"], nodeType: nil, nodeID: nil))
            #expect(try await fixture.list(kind, at: node, token: platformToken) == .ok)
            #expect(
                try await fixture.send(.DELETE, "\(kind.rawValue)/\(id)", token: platformToken)
                    .status == .noContent)
        }
    }
}
