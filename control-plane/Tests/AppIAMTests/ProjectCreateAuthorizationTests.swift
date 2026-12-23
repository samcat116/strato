import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// Creating a project decides `project:create` on the container it goes in,
/// not `org:read` on the organization.
///
/// Membership grants both, so the two questions had the same answer until
/// something told them apart: a guardrail forbidding `project:create`, or a
/// credential that carries only reads.
@Suite("Project Create Authorization", .serialized, .postgresFixture)
final class ProjectCreateAuthorizationTests {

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
        let folder: OrganizationalUnit
        let member: User

        var organizationRoute: String {
            get throws { "/api/organizations/\(try organization.requireID())/projects" }
        }
        var folderRoute: String {
            get throws {
                "/api/organizations/\(try organization.requireID())/ous/\(try folder.requireID())/projects"
            }
        }
    }

    /// An organization with one folder, and a member holding no role binding:
    /// everything they may do here comes from membership.
    private func makeFixture(_ app: Application, prefix: String) async throws -> Fixture {
        let builder = TestDataBuilder(db: app.db)
        let organization = try await builder.createOrganization(name: "\(prefix) Org")
        let folder = try await builder.createOU(name: "Platform", description: "d", organization: organization)
        let member = try await builder.createUser(username: "\(prefix)-member", email: "\(prefix)-member@example.com")
        try await builder.addUserToOrganization(user: member, organization: organization, role: "member")
        return Fixture(organization: organization, folder: folder, member: member)
    }

    private func create(
        _ app: Application, at path: String, named name: String, token: String
    ) async throws -> HTTPStatus {
        var status: HTTPStatus = .internalServerError
        try await app.test(.POST, path) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            try req.content.encode(
                CreateProjectRequest(
                    name: name, description: "d", organizationalUnitId: nil,
                    defaultEnvironment: nil, environments: nil))
        } afterResponse: { res in
            status = res.status
        }
        return status
    }

    private func rebuildPolicySet(_ app: Application) async throws {
        let version = try await PolicySetVersionService.current(on: app.db)
        await app.cedarPolicySet.rebuild(version: version, on: app.db)
    }

    private func decisions(_ app: Application, onNode nodeID: UUID) async throws -> [IAMDecisionLog] {
        await app.iamDecisionRecorder.flush()
        return try await IAMDecisionLog.query(on: app.db)
            .filter(\.$nodeID == nodeID)
            .all()
    }

    @Test("A member creates projects on project:create decisions at the organization and the folder")
    func memberIsAllowed() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "pc-member")
            let token = try await fixture.member.generateAPIKey(on: app.db)

            #expect(
                try await create(app, at: try fixture.organizationRoute, named: "root-project", token: token) == .ok)
            #expect(try await create(app, at: try fixture.folderRoute, named: "folder-project", token: token) == .ok)

            let atOrganization = try await decisions(app, onNode: try fixture.organization.requireID())
            #expect(atOrganization.contains { $0.action == "project:create" && $0.decision == "allow" })
            let atFolder = try await decisions(app, onNode: try fixture.folder.requireID())
            #expect(atFolder.contains { $0.action == "project:create" && $0.decision == "allow" })
        }
    }

    @Test("A credential that carries only org:read cannot create a project")
    func readOnlyCredentialIsRefused() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "pc-read-only")
            let token = try await fixture.member.generateAPIKey(
                on: app.db, name: "read-only",
                restriction: try CredentialRestriction.validated(
                    actions: ["org:read"], nodeType: nil, nodeID: nil))

            #expect(
                try await create(app, at: try fixture.organizationRoute, named: "root-project", token: token)
                    == .forbidden)
            #expect(
                try await create(app, at: try fixture.folderRoute, named: "folder-project", token: token)
                    == .forbidden)
            let created = try await Project.query(on: app.db)
                .filter(\.$name ~~ ["root-project", "folder-project"])
                .count()
            #expect(created == 0)

            let atOrganization = try await decisions(app, onNode: try fixture.organization.requireID())
            let deny = try #require(atOrganization.first { $0.action == "project:create" })
            #expect(deny.decision != "allow")
            #expect(deny.tier == CedarCheckDecision.credentialTier)
        }
    }

    @Test("A guardrail forbidding project:create on a folder closes that folder and nothing else")
    func folderScopedForbidIsHonored() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "pc-guarded")
            let token = try await fixture.member.generateAPIKey(on: app.db)
            _ = try await GuardrailStore.create(
                name: "no-projects-in-platform", description: nil, effect: nil,
                node: IAMNode(type: .organizationalUnit, id: try fixture.folder.requireID()),
                actions: ["project:create"], principalMatch: .any, resourceMatch: .any,
                createdBy: nil, on: app.db)
            try await rebuildPolicySet(app)

            #expect(
                try await create(app, at: try fixture.folderRoute, named: "folder-project", token: token)
                    == .forbidden)
            #expect(try await Project.query(on: app.db).filter(\.$name == "folder-project").count() == 0)
            #expect(
                try await create(app, at: try fixture.organizationRoute, named: "root-project", token: token) == .ok)
        }
    }

    @Test("A credential confined to a folder creates projects there and nowhere else")
    func folderConfinedCredentialIsAllowedInItsFolder() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "pc-confined")
            let token = try await fixture.member.generateAPIKey(
                on: app.db, name: "folder-confined",
                restriction: try CredentialRestriction.validated(
                    actions: ["project:create"],
                    nodeType: IAMNodeType.organizationalUnit.rawValue,
                    nodeID: try fixture.folder.requireID()))

            #expect(try await create(app, at: try fixture.folderRoute, named: "folder-project", token: token) == .ok)
            #expect(
                try await create(app, at: try fixture.organizationRoute, named: "root-project", token: token)
                    == .forbidden)
        }
    }

    @Test("A non-member is refused on both routes")
    func nonMemberIsRefused() async throws {
        try await withApp { app in
            let fixture = try await makeFixture(app, prefix: "pc-outsider")
            let outsider = try await TestDataBuilder(db: app.db).createUser(
                username: "pc-outsider", email: "pc-outsider@example.com")
            let token = try await outsider.generateAPIKey(on: app.db)

            #expect(
                try await create(app, at: try fixture.organizationRoute, named: "root-project", token: token)
                    == .forbidden)
            #expect(
                try await create(app, at: try fixture.folderRoute, named: "folder-project", token: token)
                    == .forbidden)
        }
    }
}
