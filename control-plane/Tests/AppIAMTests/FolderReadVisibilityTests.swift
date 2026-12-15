import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// The folder detail and subtree routes decide `folder:read` on what they
/// return (STR-371).
///
/// Bare organization membership grants `org:read` and `project:create`, nothing
/// below. The list endpoints already filtered folders per row; these two routes
/// took a folder id and answered on membership alone, so anyone who knew an id
/// could read the folder and every name, description and count beneath it.
@Suite("Folder Read Visibility", .serialized, .postgresFixture)
final class FolderReadVisibilityTests {

    private func withApp(_ test: (Application) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            try await test(app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    /// Engineering
    /// ├── Backend
    /// └── Secret Plans
    ///     └── Payroll
    private struct Fixture {
        let organization: Organization
        let root: OrganizationalUnit
        let backend: OrganizationalUnit
        let secret: OrganizationalUnit
        let payroll: OrganizationalUnit
    }

    private func makeFixture(_ builder: TestDataBuilder, prefix: String) async throws -> Fixture {
        let organization = try await builder.createOrganization(name: "\(prefix) Org")
        let root = try await builder.createOU(
            name: "Engineering", description: "root-description", organization: organization)
        let backend = try await builder.createOU(
            name: "Backend", description: "backend-description", organization: organization, parentOU: root)
        let secret = try await builder.createOU(
            name: "Secret Plans", description: "secret-description", organization: organization, parentOU: root)
        let payroll = try await builder.createOU(
            name: "Payroll", description: "payroll-description", organization: organization, parentOU: secret)
        _ = try await builder.createProject(name: "Root Project", description: "d", ou: root)
        _ = try await builder.createProject(name: "Secret Project A", description: "d", ou: secret)
        _ = try await builder.createProject(name: "Secret Project B", description: "d", ou: secret)
        _ = try await builder.createProject(name: "Payroll Project", description: "d", ou: payroll)
        return Fixture(organization: organization, root: root, backend: backend, secret: secret, payroll: payroll)
    }

    private func member(
        _ app: Application, _ builder: TestDataBuilder, _ fixture: Fixture, username: String,
        role: String = "member"
    ) async throws -> (User, String) {
        let user = try await builder.createUser(username: username, email: "\(username)@example.com")
        try await builder.addUserToOrganization(user: user, organization: fixture.organization, role: role)
        return (user, try await user.generateAPIKey(on: app.db))
    }

    private func grantViewer(_ app: Application, to user: User, on folder: OrganizationalUnit) async throws {
        try await RoleBindingService.grant(
            principalType: .user, principalID: try user.requireID(), role: .viewer,
            nodeType: .organizationalUnit, nodeID: try folder.requireID(), createdBy: nil, on: app.db)
    }

    private func rebuildPolicySet(_ app: Application) async throws {
        let version = try await PolicySetVersionService.current(on: app.db)
        await app.cedarPolicySet.rebuild(version: version, on: app.db)
    }

    /// Forbids `folder:read` on `folder` alone, not the folders beneath it — the
    /// shape that leaves a readable folder under an unreadable one.
    private func forbidReadOfExactly(_ app: Application, _ folder: OrganizationalUnit) async throws {
        let node = IAMNode(type: .organizationalUnit, id: try folder.requireID())
        _ = try await GuardrailStore.createAuthored(
            name: "hide-\(try folder.requireID())", description: nil, node: node,
            cedarText:
                "forbid(principal, action in [Action::\"folder:read\"], resource == \(node.cedarUID.cedarLiteral));",
            createdBy: nil, engine: app.cedarEngine, on: app.db)
        try await rebuildPolicySet(app)
    }

    private struct Fetched {
        let status: HTTPStatus
        let body: String
    }

    private func get(_ app: Application, _ path: String, token: String) async throws -> Fetched {
        var fetched = Fetched(status: .internalServerError, body: "")
        try await app.test(.GET, path) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
        } afterResponse: { res in
            fetched = Fetched(status: res.status, body: res.body.string)
        }
        return fetched
    }

    private func showPath(_ fixture: Fixture, _ folder: OrganizationalUnit) throws -> String {
        "/api/organizations/\(try fixture.organization.requireID())/ous/\(try folder.requireID())"
    }

    private func treePath(_ fixture: Fixture, _ folder: OrganizationalUnit) throws -> String {
        try showPath(fixture, folder) + "/tree"
    }

    private func decodeTree(_ body: String) throws -> OrganizationalUnitTreeResponse {
        try JSONDecoder().decode(OrganizationalUnitTreeResponse.self, from: Data(body.utf8))
    }

    /// Names of every node in a tree, depth first.
    private func names(_ tree: OrganizationalUnitTreeResponse) -> [String] {
        [tree.name] + tree.children.flatMap(names)
    }

    /// Nothing that describes `folders` appears in a refusal or response body.
    private func expectNoDisclosure(of folders: [OrganizationalUnit], in body: String) {
        for folder in folders {
            #expect(!body.contains(folder.name), "body names \(folder.name): \(body)")
            #expect(!body.contains(folder.description), "body describes \(folder.name): \(body)")
            #expect(!body.contains(folder.id!.uuidString), "body carries the id of \(folder.name): \(body)")
        }
    }

    // MARK: - Bare membership

    @Test("A bare member who knows a folder id is refused its detail and its tree")
    func bareMemberIsRefused() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let fixture = try await makeFixture(builder, prefix: "bare")
            let (_, token) = try await member(app, builder, fixture, username: "folder-bare")

            for path in [try showPath(fixture, fixture.root), try treePath(fixture, fixture.root)] {
                let response = try await get(app, path, token: token)
                #expect(response.status == .forbidden, "GET \(path) -> \(response.status)")
                expectNoDisclosure(
                    of: [fixture.backend, fixture.secret, fixture.payroll], in: response.body)
                #expect(!response.body.contains("Engineering"))
                #expect(!response.body.contains("projectCount"))
                #expect(!response.body.contains("childOuCount"))
            }
        }
    }

    // MARK: - A grant on the root

    @Test("A grant on a folder reads its detail and its whole subtree")
    func rootGrantReadsTheSubtree() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let fixture = try await makeFixture(builder, prefix: "granted")
            let (user, token) = try await member(app, builder, fixture, username: "folder-granted")
            try await grantViewer(app, to: user, on: fixture.root)

            let detail = try await get(app, try showPath(fixture, fixture.root), token: token)
            #expect(detail.status == .ok, "\(detail.status): \(detail.body)")
            #expect(detail.body.contains("Engineering"))

            let response = try await get(app, try treePath(fixture, fixture.root), token: token)
            #expect(response.status == .ok, "\(response.status): \(response.body)")
            let tree = try decodeTree(response.body)
            #expect(Set(names(tree)) == ["Engineering", "Backend", "Secret Plans", "Payroll"])
            #expect(tree.projectCount == 1)
        }
    }

    @Test("A grant on a child folder does not read its parent")
    func childGrantDoesNotReachTheParent() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let fixture = try await makeFixture(builder, prefix: "child")
            let (user, token) = try await member(app, builder, fixture, username: "folder-child")
            try await grantViewer(app, to: user, on: fixture.backend)

            #expect(try await get(app, try showPath(fixture, fixture.backend), token: token).status == .ok)
            #expect(try await get(app, try treePath(fixture, fixture.backend), token: token).status == .ok)

            for path in [try showPath(fixture, fixture.root), try treePath(fixture, fixture.root)] {
                let response = try await get(app, path, token: token)
                #expect(response.status == .forbidden, "GET \(path) -> \(response.status)")
                #expect(!response.body.contains("Engineering"))
                expectNoDisclosure(of: [fixture.secret, fixture.payroll], in: response.body)
            }
        }
    }

    // MARK: - Hidden descendants

    @Test("A descendant-specific forbid removes that branch from the tree and refuses its detail")
    func descendantForbidPrunesTheBranch() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let fixture = try await makeFixture(builder, prefix: "forbid")
            let (user, token) = try await member(app, builder, fixture, username: "folder-forbid")
            try await grantViewer(app, to: user, on: fixture.root)
            // A matcher guardrail ceilings the folder and everything in it.
            _ = try await GuardrailStore.create(
                name: "no-secret-read", description: nil, effect: nil,
                node: IAMNode(type: .organizationalUnit, id: try fixture.secret.requireID()),
                actions: ["folder:read"], principalMatch: .any, resourceMatch: .any,
                createdBy: nil, on: app.db)
            try await rebuildPolicySet(app)

            let response = try await get(app, try treePath(fixture, fixture.root), token: token)
            #expect(response.status == .ok, "\(response.status): \(response.body)")
            let tree = try decodeTree(response.body)
            #expect(names(tree) == ["Engineering", "Backend"])
            expectNoDisclosure(of: [fixture.secret, fixture.payroll], in: response.body)

            for folder in [fixture.secret, fixture.payroll] {
                for path in [try showPath(fixture, folder), try treePath(fixture, folder)] {
                    let refused = try await get(app, path, token: token)
                    #expect(refused.status == .forbidden, "GET \(path) -> \(refused.status)")
                    expectNoDisclosure(of: [fixture.secret, fixture.payroll], in: refused.body)
                }
            }
        }
    }

    @Test("A readable folder under a hidden one is hoisted, and the hidden one leaves no trace")
    func readableDescendantOfHiddenFolderIsHoisted() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let fixture = try await makeFixture(builder, prefix: "mixed")
            let (user, token) = try await member(app, builder, fixture, username: "folder-mixed")
            try await grantViewer(app, to: user, on: fixture.root)
            try await forbidReadOfExactly(app, fixture.secret)

            let response = try await get(app, try treePath(fixture, fixture.root), token: token)
            #expect(response.status == .ok, "\(response.status): \(response.body)")
            let tree = try decodeTree(response.body)

            // Payroll is readable, so it stays, directly under the nearest node
            // the caller can see.
            #expect(Set(tree.children.map(\.name)) == ["Backend", "Payroll"])
            #expect(tree.children.allSatisfy { $0.children.isEmpty })
            // Secret Plans is gone: no node, no name, no description. Its two
            // projects are not folded into anyone else's count either.
            #expect(!response.body.contains("Secret Plans"))
            #expect(!response.body.contains("secret-description"))
            #expect(tree.projectCount == 1)
            #expect(tree.children.first { $0.name == "Payroll" }?.projectCount == 1)

            let hidden = try await get(app, try showPath(fixture, fixture.secret), token: token)
            #expect(hidden.status == .forbidden)
            #expect(!hidden.body.contains("Secret Plans"))
            #expect(try await get(app, try showPath(fixture, fixture.payroll), token: token).status == .ok)
        }
    }

    @Test("An org admin still reads the whole tree")
    func adminReadsEverything() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let fixture = try await makeFixture(builder, prefix: "admin")
            let (_, token) = try await member(app, builder, fixture, username: "folder-admin", role: "admin")

            let response = try await get(app, try treePath(fixture, fixture.root), token: token)
            #expect(response.status == .ok)
            let tree = try decodeTree(response.body)
            #expect(Set(names(tree)) == ["Engineering", "Backend", "Secret Plans", "Payroll"])
            let secret = try #require(tree.children.first { $0.name == "Secret Plans" })
            #expect(secret.projectCount == 2)
            #expect(secret.children.map(\.name) == ["Payroll"])
        }
    }

    // MARK: - Organization mismatch

    @Test("A folder id from another organization is refused without describing the folder")
    func wrongOrganizationIsRefused() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let fixture = try await makeFixture(builder, prefix: "home")
            let other = try await makeFixture(builder, prefix: "elsewhere")
            // An admin of the home org: every refusal below is about the
            // mismatch, not a missing grant.
            let (_, token) = try await member(app, builder, fixture, username: "folder-home", role: "admin")

            for folder in [other.root, other.secret] {
                let base = "/api/organizations/\(try fixture.organization.requireID())/ous/\(try folder.requireID())"
                for path in [base, base + "/tree"] {
                    let response = try await get(app, path, token: token)
                    #expect(response.status == .badRequest, "GET \(path) -> \(response.status)")
                    #expect(!response.body.contains(folder.name))
                    #expect(!response.body.contains(folder.description))
                }
            }
        }
    }
}
