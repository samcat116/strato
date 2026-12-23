import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// The group routes decide `group:read` and `group:manage`, not `org:read` and
/// `org:update`.
///
/// Both actions were in the vocabulary with nothing asking about them, so
/// membership alone listed every group and its members' emails, and a
/// guardrail or credential naming either action restricted nothing.
@Suite("Group Authorization", .serialized, .postgresFixture)
final class GroupAuthorizationTests {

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
        let group: Group
        let admin: User
    }

    private func makeFixture(_ app: Application, prefix: String) async throws -> Fixture {
        let builder = TestDataBuilder(db: app.db)
        let organization = try await builder.createOrganization(name: "\(prefix) Org")
        let group = try await builder.createGroup(name: "Engineers", description: "d", organization: organization)
        let admin = try await builder.createUser(username: "\(prefix)-admin", email: "\(prefix)-admin@example.com")
        try await builder.addUserToOrganization(user: admin, organization: organization, role: "admin")
        return Fixture(organization: organization, group: group, admin: admin)
    }

    private func member(
        _ app: Application, of fixture: Fixture, named name: String, role: String
    ) async throws -> String {
        let builder = TestDataBuilder(db: app.db)
        let user = try await builder.createUser(username: name, email: "\(name)@example.com")
        try await builder.addUserToOrganization(user: user, organization: fixture.organization, role: role)
        return try await user.generateAPIKey(on: app.db)
    }

    private func base(_ fixture: Fixture) throws -> String {
        "/api/organizations/\(try fixture.organization.requireID())/groups"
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

    /// The actions decided on the organization node, flushed out of the
    /// batching recorder first.
    private func decidedActions(_ app: Application, on fixture: Fixture) async throws -> Set<String> {
        await app.iamDecisionRecorder.flush()
        return Set(
            try await IAMDecisionLog.query(on: app.db)
                .filter(\.$nodeID == (try fixture.organization.requireID()))
                .all()
                .compactMap(\.action))
    }

    @Test("Membership alone no longer reads groups or their members")
    func bareMemberCannotReadGroups() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "grp-bare")
            let token = try await member(app, of: fixture, named: "grp-bare-member", role: "member")
            let group = "\(try base(fixture))/\(try fixture.group.requireID())"

            #expect(try await send(app, .GET, try base(fixture), token: token) == .forbidden)
            #expect(try await send(app, .GET, group, token: token) == .forbidden)
            #expect(try await send(app, .GET, "\(group)/members", token: token) == .forbidden)

            let actions = try await decidedActions(app, on: fixture)
            #expect(actions.contains("group:read"))
            #expect(!actions.contains("org:read"))
        }
    }

    @Test("A viewer reads groups but cannot manage them")
    func viewerReadsButDoesNotManage() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "grp-viewer")
            let token = try await member(app, of: fixture, named: "grp-viewer-user", role: "viewer")
            let group = "\(try base(fixture))/\(try fixture.group.requireID())"

            #expect(try await send(app, .GET, try base(fixture), token: token) == .ok)
            #expect(try await send(app, .GET, group, token: token) == .ok)
            #expect(try await send(app, .GET, "\(group)/members", token: token) == .ok)

            #expect(
                try await send(app, .POST, try base(fixture), token: token, body: ["name": "New", "description": "d"])
                    == .forbidden)
            #expect(try await send(app, .PUT, group, token: token, body: ["name": "Renamed"]) == .forbidden)
            #expect(try await send(app, .DELETE, group, token: token) == .forbidden)
            #expect(try await Group.find(fixture.group.id, on: app.db)?.name == "Engineers")
        }
    }

    @Test("A credential restricted to org:read and org:update reaches no group route")
    func orgOnlyCredentialIsRefused() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "grp-org-only")
            let token = try await fixture.admin.generateAPIKey(
                on: app.db, name: "org-only",
                restriction: try CredentialRestriction.validated(
                    actions: ["org:read", "org:update"], nodeType: nil, nodeID: nil))
            let group = "\(try base(fixture))/\(try fixture.group.requireID())"

            #expect(try await send(app, .GET, try base(fixture), token: token) == .forbidden)
            #expect(
                try await send(app, .POST, try base(fixture), token: token, body: ["name": "New", "description": "d"])
                    == .forbidden)
            #expect(try await send(app, .DELETE, group, token: token) == .forbidden)
            #expect(try await Group.find(fixture.group.id, on: app.db) != nil)

            let actions = try await decidedActions(app, on: fixture)
            #expect(actions.isSuperset(of: ["group:read", "group:manage"]))
            // The handlers never fell back to the organization-level questions.
            #expect(actions.isDisjoint(with: ["org:read", "org:update"]))
        }
    }

    @Test("A guardrail forbidding group:manage stops an admin who may still read groups and update the organization")
    func manageForbidIsHonored() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "grp-guarded")
            let token = try await fixture.admin.generateAPIKey(on: app.db)
            _ = try await GuardrailStore.create(
                name: "groups-are-synced", description: nil, effect: nil,
                node: IAMNode(type: .organization, id: try fixture.organization.requireID()),
                actions: ["group:manage"], principalMatch: .any, resourceMatch: .any,
                createdBy: nil, on: app.db)
            try await rebuildPolicySet(app)
            let group = "\(try base(fixture))/\(try fixture.group.requireID())"

            #expect(
                try await send(app, .POST, try base(fixture), token: token, body: ["name": "New", "description": "d"])
                    == .forbidden)
            #expect(try await send(app, .PUT, group, token: token, body: ["name": "Renamed"]) == .forbidden)
            #expect(try await send(app, .DELETE, group, token: token) == .forbidden)
            #expect(try await Group.find(fixture.group.id, on: app.db)?.name == "Engineers")

            // Only group management is ceilinged.
            #expect(try await send(app, .GET, try base(fixture), token: token) == .ok)
            #expect(
                try await send(
                    app, .PUT, "/api/organizations/\(try fixture.organization.requireID())", token: token,
                    body: ["description": "still editable"]) == .ok)
        }
    }

    @Test("An ordinary org admin manages groups on group:manage decisions")
    func ordinaryAdminIsAllowed() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "grp-admin")
            let token = try await fixture.admin.generateAPIKey(on: app.db)
            let group = "\(try base(fixture))/\(try fixture.group.requireID())"

            #expect(
                try await send(app, .POST, try base(fixture), token: token, body: ["name": "New", "description": "d"])
                    == .ok)
            #expect(try await send(app, .PUT, group, token: token, body: ["name": "Renamed"]) == .ok)
            #expect(try await send(app, .DELETE, group, token: token) == .noContent)

            let actions = try await decidedActions(app, on: fixture)
            #expect(actions.contains("group:manage"))
            #expect(!actions.contains("org:update"))
        }
    }
}
