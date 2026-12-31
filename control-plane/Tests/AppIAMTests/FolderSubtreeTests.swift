import Fluent
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Covers the materialized-path prefix matching that replaced the folder-tree
/// walk and the unindexable `LIKE '%<uuid>%'` descendant lookup (issue #692).
@Suite("Folder Subtree Tests", .serialized, .postgresFixture)
struct FolderSubtreeTests {

    /// Boots an app with an admin user (bearer token) and an organization.
    private func withOrgApp(
        _ test: (Application, Organization, TestDataBuilder, String) async throws -> Void
    ) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "folderadmin", email: "folders@example.com")
            let org = try await builder.createOrganization(name: "Folder Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, org, builder, token)
        }
    }

    @Test("descendants spans the whole subtree and excludes siblings")
    func descendantsSpanSubtree() async throws {
        try await withOrgApp { app, org, builder, _ in
            let engineering = try await builder.createOU(
                name: "Engineering", description: "d", organization: org)
            let teamA = try await builder.createOU(
                name: "TeamA", description: "d", organization: org, parentOU: engineering)
            let squad = try await builder.createOU(
                name: "Squad", description: "d", organization: org, parentOU: teamA)
            let marketing = try await builder.createOU(
                name: "Marketing", description: "d", organization: org)

            let descendantIDs = Set(try await engineering.descendants(on: app.db).compactMap { $0.id })
            #expect(descendantIDs == Set([teamA.id!, squad.id!]))
            #expect(!descendantIDs.contains(engineering.id!))
            #expect(!descendantIDs.contains(marketing.id!))

            // A leaf has no descendants.
            let leafDescendants = try await squad.descendants(on: app.db)
            #expect(leafDescendants.isEmpty)
        }
    }

    @Test("A folder quota measures workloads moved into its subtree")
    func folderQuotaFollowsMovedSubtree() async throws {
        try await withOrgApp { app, org, builder, token in
            let engineering = try await builder.createOU(
                name: "Engineering", description: "d", organization: org)
            let platform = try await builder.createOU(
                name: "Platform", description: "d", organization: org)
            let teamA = try await builder.createOU(
                name: "TeamA", description: "d", organization: org, parentOU: engineering)
            let project = try await builder.createProject(name: "App", description: "p", ou: teamA)
            _ = try await builder.createVM(name: "one", project: project)  // cpu 2

            let platformQuota = try await builder.createResourceQuota(name: "platform", ou: platform)
            let before = try await QuotaUsageAggregator.measure(quota: platformQuota, on: app.db)
            #expect(before.vmCount == 0)

            try await app.test(.POST, "/api/organizations/\(org.id!)/ous/\(teamA.id!)/move") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(MoveOrganizationalUnitRequest(newParentOuId: platform.id))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            let after = try await QuotaUsageAggregator.measure(quota: platformQuota, on: app.db)
            #expect(after.vmCount == 1)
            #expect(after.vcpus == 2)
        }
    }
}
