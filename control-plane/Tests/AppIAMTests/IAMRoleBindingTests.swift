import Fluent
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// The service that writes role bindings. The bindings are what the Cedar
/// evaluator authorizes from.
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

    /// Bindings have no foreign key to their principal, so this check is all
    /// that keeps a grant from outliving a principal deleted at the same time.
    @Test(
        "A membership grant to a principal that is gone is refused before anything is written",
        arguments: [IAMPrincipalType.user, .group, .serviceAccount, .workload])
    func grantToMissingPrincipal(type: IAMPrincipalType) async throws {
        try await withApp { app in
            let organization = try await TestDataBuilder(db: app.db).createOrganization()
            let node = IAMNode(type: .organization, id: try organization.requireID())
            let principal = UUID()

            let error = await #expect(throws: Abort.self) {
                try await RoleBindingService.withMembershipNodeLocked(node, to: (type, principal), on: app.db) { db in
                    try await RoleBindingService.grant(
                        principalType: type, principalID: principal, role: .admin,
                        nodeType: .organization, nodeID: node.id, createdBy: nil, on: db)
                }
            }
            #expect(error?.status == .notFound)
            #expect(error?.reason == "The principal of this grant no longer exists")

            let written = try await RoleBinding.query(on: app.db)
                .filter(\.$principalID == principal).count()
            #expect(written == 0)
        }
    }
}
