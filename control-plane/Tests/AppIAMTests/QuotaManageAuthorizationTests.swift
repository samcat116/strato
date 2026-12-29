import AppTestSupport
import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import App

/// Organization and folder quotas are changed with `quota:manage`, like a
/// project's, and not with `org:update` (#1940).
@Suite("Quota Manage Authorization", .serialized, .postgresFixture)
struct QuotaManageAuthorizationTests {

    private struct Fixture {
        let app: Application
        let organization: Organization
        let folder: OrganizationalUnit
        let admin: User

        /// The scopes a quota can be put on above a project.
        func paths() throws -> [String] {
            let base = "/api/organizations/\(try organization.requireID())"
            return ["\(base)/quotas", "\(base)/ous/\(try folder.requireID())/quotas"]
        }

        func send(_ method: HTTPMethod, _ path: String, token: String, name: String? = nil) async throws
            -> TestingHTTPResponse
        {
            var response: TestingHTTPResponse?
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                if let name {
                    try req.content.encode(
                        CreateResourceQuotaRequest(
                            name: name, maxVCPUs: 4, maxMemoryGB: 8, maxStorageGB: 100, maxVMs: 2,
                            maxSandboxes: nil, maxVolumes: nil, maxNetworks: nil, maxLoadBalancers: nil,
                            environment: nil, isEnabled: true))
                }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        func key(_ actions: [String]) async throws -> String {
            try await admin.generateAPIKey(
                on: app.db, name: actions.joined(separator: " "),
                restriction: CredentialRestriction.validated(actions: actions, nodeType: nil, nodeID: nil))
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Quota org")
            let folder = try await builder.createOU(name: "Folder", description: "", organization: organization)
            let admin = try await builder.createUser(username: "quota-admin", email: "quota@example.com")
            try await builder.addUserToOrganization(user: admin, organization: organization, role: "admin")
            try await test(Fixture(app: app, organization: organization, folder: folder, admin: admin))
        }
    }

    @Test("A key for quotas changes them, and a key for the organization's settings doesn't")
    func credentialsAreAskedForQuotaManage() async throws {
        try await withFixture { fixture in
            let settings = try await fixture.key(["org:read", "org:update", "quota:read"])
            let quotas = try await fixture.key(["org:read", "quota:read", "quota:manage"])
            for path in try fixture.paths() {
                #expect(try await fixture.send(.POST, path, token: settings, name: "limit").status == .forbidden)
                let created = try await fixture.send(.POST, path, token: quotas, name: "limit")
                #expect(created.status == .ok, "\(created.body.string)")
                let id = try #require(try created.content.decode(ResourceQuotaResponse.self).id)
                #expect(try await fixture.send(.DELETE, "/api/quotas/\(id)", token: settings).status == .forbidden)
                #expect(try await fixture.send(.DELETE, "/api/quotas/\(id)", token: quotas).status == .noContent)
            }
        }
    }

    @Test("A guardrail on a folder's quotas counts, and a folder admin can't raise the folder's limit")
    func folderIsAskedToo() async throws {
        try await withFixture { fixture in
            let folder = IAMNode(type: .organizationalUnit, id: try fixture.folder.requireID())
            let builder = TestDataBuilder(db: fixture.app.db)
            let delegate = try await builder.createUser(username: "quota-delegate", email: "delegate@example.com")
            try await builder.addUserToOrganization(
                user: delegate, organization: fixture.organization, role: "member")
            try await RoleBindingService.grant(
                principalType: .user, principalID: delegate.requireID(), role: .admin,
                nodeType: folder.type, nodeID: folder.id, createdBy: nil, on: fixture.app.db)
            let paths = try fixture.paths()
            let delegateToken = try await delegate.generateAPIKey(on: fixture.app.db)
            #expect(try await fixture.send(.POST, paths[1], token: delegateToken, name: "mine").status == .forbidden)

            _ = try await GuardrailStore.create(
                name: "fixed-limits", description: nil, effect: nil, node: folder, actions: ["quota:manage"],
                principalMatch: .any, resourceMatch: .any, createdBy: nil, on: fixture.app.db)
            let version = try await PolicySetVersionService.current(on: fixture.app.db)
            await fixture.app.cedarPolicySet.rebuild(version: version, on: fixture.app.db)
            let token = try await fixture.admin.generateAPIKey(on: fixture.app.db)
            #expect(try await fixture.send(.POST, paths[0], token: token, name: "limit").status == .ok)
            #expect(try await fixture.send(.POST, paths[1], token: token, name: "limit").status == .forbidden)
        }
    }
}
