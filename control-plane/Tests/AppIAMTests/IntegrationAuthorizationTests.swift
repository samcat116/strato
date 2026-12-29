import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// Webhooks, SSF streams, SCIM tokens, and registry credentials decide actions
/// of their own (STR-410), not `org:read`, `org:update`, or `iam:setPolicy`.
///
/// Each surface answers the same questions, so the tests run over all four:
/// who reads, who mutates, and whether a guardrail or credential naming the
/// surface's action (or only the borrowed one) does what it says.
@Suite("Integration Authorization", .serialized, .postgresFixture)
final class IntegrationAuthorizationTests {

    /// One integration surface, over a row that already exists.
    struct Surface: Sendable, CustomTestStringConvertible {
        let name: String
        let service: String
        /// The actions the surface used to borrow.
        let borrowed: [String]
        /// The lowest seeded role holding `<service>:read`.
        let readRole: IAMRole
        let updateMethod: HTTPMethod
        let updateBody: [String: String]
        let hasItemRead: Bool

        var read: String { "\(service):read" }
        var manage: String { "\(service):manage" }
        var testDescription: String { name }
    }

    static let surfaces: [Surface] = [
        Surface(
            name: "webhooks", service: "webhook", borrowed: ["org:read", "org:update"], readRole: .admin,
            updateMethod: .PUT, updateBody: ["name": "Renamed"], hasItemRead: true),
        Surface(
            name: "ssf-streams", service: "ssf", borrowed: ["org:read", "org:update"], readRole: .admin,
            updateMethod: .PUT, updateBody: ["name": "Renamed"], hasItemRead: true),
        Surface(
            name: "scim-tokens", service: "scim", borrowed: ["org:read", "org:update"], readRole: .admin,
            updateMethod: .PATCH, updateBody: ["name": "Renamed"], hasItemRead: true),
        Surface(
            name: "registry-credentials", service: "registrycredential",
            borrowed: ["project:read", "iam:setPolicy"], readRole: .viewer,
            updateMethod: .PUT, updateBody: ["username": "renamed"], hasItemRead: false),
    ]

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
        let project: Project
        let admin: User
        let collection: String
        let item: String
    }

    private func makeFixture(_ app: Application, _ surface: Surface) async throws -> Fixture {
        let builder = TestDataBuilder(db: app.db)
        let organization = try await builder.createOrganization(name: "\(surface.name) Org")
        let project = try await builder.createProject(name: "P", description: "d", organization: organization)
        let admin = try await builder.createUser(username: "integration-admin", email: "admin@example.com")
        try await builder.addUserToOrganization(user: admin, organization: organization, role: "admin")
        let orgID = try organization.requireID()
        let projectID = try project.requireID()
        let adminID = try admin.requireID()

        let collection: String
        let rowID: UUID
        switch surface.service {
        case "webhook":
            let row = WebhookSubscription(
                organizationID: orgID, projectID: nil, name: "hook",
                url: "https://hooks.example.com/token-in-url", eventTypes: [],
                signingSecret: try app.secretsEncryption.encrypt("whsec_test"), createdByID: adminID)
            try await row.save(on: app.db)
            rowID = try row.requireID()
            collection = "/api/organizations/\(orgID)/webhooks"
        case "ssf":
            let row = SSFStream(
                organizationID: orgID, name: "stream", transmitterURL: "https://idp.example.com",
                deliveryMethod: .push, createdByID: adminID)
            try await row.save(on: app.db)
            rowID = try row.requireID()
            collection = "/api/organizations/\(orgID)/ssf-streams"
        case "scim":
            let row = SCIMToken(
                organizationID: orgID, name: "okta", tokenHash: "hash", tokenPrefix: "scim_abc",
                createdByID: adminID)
            try await row.save(on: app.db)
            rowID = try row.requireID()
            collection = "/organizations/\(orgID)/settings/scim-tokens"
        default:
            let row = RegistryPullSecret(
                projectID: projectID, registry: "ghcr.io", username: "bot",
                secret: try app.secretsEncryption.encrypt("s"))
            try await row.save(on: app.db)
            rowID = try row.requireID()
            collection = "/api/projects/\(projectID)/registry-credentials"
        }
        return Fixture(
            organization: organization, project: project, admin: admin,
            collection: collection, item: "\(collection)/\(rowID)")
    }

    /// A member of the fixture's organization, with an optional seeded role on
    /// it, as an API token.
    private func member(_ app: Application, of fixture: Fixture, role: IAMRole?) async throws -> String {
        let builder = TestDataBuilder(db: app.db)
        let name = "member-\(role?.rawValue ?? "bare")"
        let user = try await builder.createUser(username: name, email: "\(name)@example.com")
        try await builder.addUserToOrganization(user: user, organization: fixture.organization, role: "member")
        if let role {
            try await RoleBindingService.grant(
                principalType: .user, principalID: try user.requireID(), role: role,
                nodeType: .organization, nodeID: try fixture.organization.requireID(), createdBy: nil, on: app.db)
        }
        return try await user.generateAPIKey(on: app.db)
    }

    private func adminToken(
        _ app: Application, _ fixture: Fixture, restrictedTo actions: [String]
    ) async throws -> String {
        try await fixture.admin.generateAPIKey(
            on: app.db, name: "restricted",
            restriction: try CredentialRestriction.validated(actions: actions, nodeType: nil, nodeID: nil))
    }

    private func send(
        _ app: Application, _ method: HTTPMethod, _ path: String, token: String, body: [String: String]? = nil
    ) async throws -> (status: HTTPStatus, body: String) {
        var result: (HTTPStatus, String) = (.internalServerError, "")
        try await app.test(method, path) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            if let body { try req.content.encode(body) }
        } afterResponse: { res in
            result = (res.status, res.body.string)
        }
        return result
    }

    /// The statuses of the surface's reads: the list, and the item if it has one.
    private func reads(
        _ app: Application, _ surface: Surface, _ fixture: Fixture, token: String
    ) async throws -> Set<HTTPStatus> {
        var statuses: Set<HTTPStatus> = [try await send(app, .GET, fixture.collection, token: token).status]
        if surface.hasItemRead {
            statuses.insert(try await send(app, .GET, fixture.item, token: token).status)
        }
        return statuses
    }

    private func update(
        _ app: Application, _ surface: Surface, _ fixture: Fixture, token: String
    ) async throws -> HTTPStatus {
        try await send(app, surface.updateMethod, fixture.item, token: token, body: surface.updateBody).status
    }

    private func decidedActions(_ app: Application) async throws -> Set<String> {
        await app.iamDecisionRecorder.flush()
        return Set(try await IAMDecisionLog.query(on: app.db).all().compactMap(\.action))
    }

    @Test("Only the surface's own roles read and mutate it", arguments: surfaces)
    func roles(_ surface: Surface) async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, surface)

            let bare = try await member(app, of: fixture, role: nil)
            #expect(try await reads(app, surface, fixture, token: bare) == [.forbidden])
            #expect(try await update(app, surface, fixture, token: bare) == .forbidden)

            for role in [IAMRole.viewer, .editor] {
                let token = try await member(app, of: fixture, role: role)
                let expected: HTTPStatus = surface.readRole == .viewer ? .ok : .forbidden
                #expect(try await reads(app, surface, fixture, token: token) == [expected], "\(role)")
                #expect(try await update(app, surface, fixture, token: token) == .forbidden, "\(role)")
                #expect(
                    try await send(app, .DELETE, fixture.item, token: token).status == .forbidden, "\(role)")
            }

            let admin = try await member(app, of: fixture, role: .admin)
            #expect(try await reads(app, surface, fixture, token: admin) == [.ok])
            #expect(try await update(app, surface, fixture, token: admin) == .ok)
            #expect(try await send(app, .DELETE, fixture.item, token: admin).status == .noContent)

            let actions = try await decidedActions(app)
            #expect(actions.isSuperset(of: [surface.read, surface.manage]))
            #expect(actions.isDisjoint(with: surface.borrowed))
        }
    }

    @Test("A credential holding only the borrowed actions reaches nothing", arguments: surfaces)
    func borrowedActionsAreNotEnough(_ surface: Surface) async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, surface)
            let token = try await adminToken(app, fixture, restrictedTo: surface.borrowed)

            #expect(try await reads(app, surface, fixture, token: token) == [.forbidden])
            #expect(try await update(app, surface, fixture, token: token) == .forbidden)
        }
    }

    @Test("A credential holding only the read action cannot mutate", arguments: surfaces)
    func readCredential(_ surface: Surface) async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, surface)

            for actions in [[surface.read], ["read"]] {
                let token = try await adminToken(app, fixture, restrictedTo: actions)
                #expect(try await reads(app, surface, fixture, token: token) == [.ok], "\(actions)")

                let refused = try await send(
                    app, surface.updateMethod, fixture.item, token: token, body: surface.updateBody)
                #expect(refused.status == .forbidden, "\(actions)")
                // The refusal names what was missing.
                #expect(refused.body.contains(surface.manage), "\(actions)")
            }
        }
    }

    @Test("A guardrail on the manage action stops an admin who may still read", arguments: surfaces)
    func guardrailIsHonored(_ surface: Surface) async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, surface)
            let token = try await fixture.admin.generateAPIKey(on: app.db)
            _ = try await GuardrailStore.create(
                name: "integrations-are-frozen", description: nil, effect: nil,
                node: IAMNode(type: .organization, id: try fixture.organization.requireID()),
                actions: [surface.manage], principalMatch: .any, resourceMatch: .any,
                createdBy: nil, on: app.db)
            let version = try await PolicySetVersionService.current(on: app.db)
            await app.cedarPolicySet.rebuild(version: version, on: app.db)

            #expect(try await update(app, surface, fixture, token: token) == .forbidden)
            #expect(try await send(app, .DELETE, fixture.item, token: token).status == .forbidden)
            #expect(try await reads(app, surface, fixture, token: token) == [.ok])
        }
    }

    @Test("A refused caller cannot tell a real id from a made-up one", arguments: surfaces.filter(\.hasItemRead))
    func refusalHidesExistence(_ surface: Surface) async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, surface)
            let token = try await member(app, of: fixture, role: nil)

            let real = try await send(app, .GET, fixture.item, token: token)
            let invented = try await send(app, .GET, "\(fixture.collection)/\(UUID())", token: token)
            #expect(real.status == .forbidden)
            #expect(invented.status == real.status)
            // The error body's key order is not stable, so compare the reason.
            let reason = "This takes \(surface.read) on the organization \(fixture.organization.name), "
            #expect(real.body.contains(reason))
            #expect(invented.body.contains(reason))
        }
    }
}
