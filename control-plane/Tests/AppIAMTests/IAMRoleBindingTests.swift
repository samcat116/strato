import Fluent
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// IAM phase 1 (issue #477): the role/action registry, the role_bindings
/// store, the dual-writes at controller mutation sites, and the
/// relational-mirror backfill. The bindings are what the Cedar evaluator
/// authorizes from; these tests assert they are written correctly.
@Suite("IAM Role Binding Tests", .serialized, .postgresFixture)
final class IAMRoleBindingTests {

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

    private func bindings(
        on db: Database, nodeType: IAMNodeType, nodeID: UUID
    ) async throws -> [RoleBinding] {
        try await RoleBinding.query(on: db)
            .filter(\.$nodeType == nodeType.rawValue)
            .filter(\.$nodeID == nodeID)
            .all()
    }

    // MARK: - Registry

    @Test("Roles nest strictly: viewer ⊂ operator ⊂ editor ⊂ admin")
    func roleNesting() {
        let viewer = IAMRoleRegistry.actions(for: .viewer)
        let op = IAMRoleRegistry.actions(for: .operator)
        let editor = IAMRoleRegistry.actions(for: .editor)
        let admin = IAMRoleRegistry.actions(for: .admin)

        #expect(viewer.isStrictSubset(of: op))
        #expect(op.isStrictSubset(of: editor))
        #expect(editor.isStrictSubset(of: admin))
        // Spot-check the doc's illustrative members.
        #expect(viewer.contains("image:download"))
        #expect(op.contains("vm:start") && !viewer.contains("vm:start"))
        #expect(editor.contains("vm:viewConsole") && !op.contains("vm:viewConsole"))
        #expect(admin.contains("iam:setPolicy") && !editor.contains("iam:setPolicy"))
    }

    // MARK: - Binding service

    @Test("Grant is an idempotent upsert, and what has expired no longer counts")
    func grantRevokeExpiry() async throws {
        try await withApp { app in
            let principal = UUID()
            let node = UUID()

            try await RoleBindingService.grant(
                principalType: .user, principalID: principal, role: .editor,
                nodeType: .project, nodeID: node, createdBy: nil, on: app.db)
            try await RoleBindingService.grant(
                principalType: .user, principalID: principal, role: .editor,
                nodeType: .project, nodeID: node, createdBy: nil, on: app.db)

            var rows = try await bindings(on: app.db, nodeType: .project, nodeID: node)
            #expect(rows.count == 1)

            // Re-granting with a TTL refreshes the existing row.
            let expiry = Date().addingTimeInterval(-60)
            try await RoleBindingService.grant(
                principalType: .user, principalID: principal, role: .editor,
                nodeType: .project, nodeID: node, createdBy: nil, expiresAt: expiry, on: app.db)
            rows = try await bindings(on: app.db, nodeType: .project, nodeID: node)
            #expect(rows.count == 1)
            #expect(rows.first?.expiresAt != nil)

            // The expired binding no longer counts.
            let active = try await RoleBinding.query(on: app.db)
                .filter(\.$nodeType == IAMNodeType.project.rawValue).filter(\.$nodeID == node).active().all()
            #expect(active.isEmpty)

            // An unexpired binding for a second role is visible.
            try await RoleBindingService.grant(
                principalType: .user, principalID: principal, role: .viewer,
                nodeType: .project, nodeID: node, createdBy: nil,
                expiresAt: Date().addingTimeInterval(3600), on: app.db)
            let activeNow = try await RoleBinding.query(on: app.db)
                .filter(\.$principalType == IAMPrincipalType.user.rawValue).filter(\.$principalID == principal).active()
                .all()
            #expect(activeNow.count == 1)
            #expect(activeNow.first?.roleID == IAMRole.viewer.seededID)

            try await RoleBindingService.revokeAll(nodeType: .project, nodeID: node, on: app.db)
            rows = try await bindings(on: app.db, nodeType: .project, nodeID: node)
            #expect(rows.isEmpty)
        }
    }

    // MARK: - Authoritative API writes

    @Test("Organization create dual-writes admin + default-project creator bindings")
    func orgCreateWritesBindings() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let creator = try await builder.createUser(username: "orgcreator", email: "orgcreator@example.com")
            let token = try await creator.generateAPIKey(on: app.db)

            var orgID: UUID?
            try await app.test(.POST, "/api/organizations") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(CreateOrganizationRequest(name: "IAM Org", description: "d"))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let body = try res.content.decode(OrganizationResponse.self)
                orgID = body.id
            }

            let createdOrgID = try #require(orgID)
            let orgBindings = try await bindings(on: app.db, nodeType: .organization, nodeID: createdOrgID)
            #expect(orgBindings.count == 1)
            #expect(orgBindings.first?.principalID == creator.id)
            #expect(orgBindings.first?.roleID == IAMRole.admin.seededID)
            #expect(orgBindings.first?.createdBy == creator.id)

            // The auto-created default project carries a creator binding.
            let defaultProject = try await Project.query(on: app.db)
                .filter(\.$organization.$id == createdOrgID)
                .first()
            let projectID = try #require(defaultProject?.id)
            let projectBindings = try await bindings(on: app.db, nodeType: .project, nodeID: projectID)
            #expect(projectBindings.count == 1)
            #expect(projectBindings.first?.principalID == creator.id)
            #expect(projectBindings.first?.roleID == IAMRole.admin.seededID)

            // The org also gets a default site so it can enroll agents right
            // away (enrollment requires one).
            let sites = try await Site.query(on: app.db)
                .filter(\.$organization.$id == createdOrgID)
                .all()
            #expect(sites.count == 1)
            #expect(sites.first?.name == Site.defaultName(forOrganizationNamed: "IAM Org"))
            #expect(sites.first?.$organizationalUnit.id == nil)
        }
    }

    @Test("Project create writes an explicit creator-admin binding")
    func projectCreateWritesCreatorBinding() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "PCB Org")
            let creator = try await builder.createUser(username: "pcbcreator", email: "pcbcreator@example.com")
            try await builder.addUserToOrganization(user: creator, organization: org, role: "member")
            creator.currentOrganizationId = org.id
            try await creator.save(on: app.db)
            let token = try await creator.generateAPIKey(on: app.db)

            var projectID: UUID?
            try await app.test(.POST, "/api/organizations/\(org.id!)/projects") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateProjectRequest(
                        name: "Created By Member", description: "d",
                        organizationalUnitId: nil, defaultEnvironment: nil, environments: nil))
            } afterResponse: { res in
                #expect(res.status == .ok || res.status == .created)
                if res.status == .ok || res.status == .created {
                    let body = try res.content.decode(ProjectResponse.self)
                    projectID = body.id
                }
            }

            let createdID = try #require(projectID)
            let rows = try await bindings(on: app.db, nodeType: .project, nodeID: createdID)
            #expect(rows.count == 1)
            #expect(rows.first?.principalID == creator.id)
            #expect(rows.first?.roleID == IAMRole.admin.seededID)
        }
    }
}
