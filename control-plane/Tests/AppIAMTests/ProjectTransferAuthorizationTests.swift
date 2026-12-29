import Fluent
import SQLKit
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("Project transfer authorization", .serialized, .postgresFixture)
final class ProjectTransferAuthorizationTests {
    private struct Fixture: Sendable {
        let org: Organization
        let outer: OrganizationalUnit
        let inner: OrganizationalUnit
        let target: OrganizationalUnit
        let project: Project
        let user: User
        let token: String

        var projectNode: IAMNode { IAMNode(type: .project, id: project.id!) }
    }

    private func withFixture(
        orgAdmin: Bool = false, _ test: (Application, Fixture) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Transfer org")
            let outer = try await builder.createOU(name: "Outer", description: "d", organization: org)
            let inner = try await builder.createOU(name: "Inner", description: "d", organization: org, parentOU: outer)
            let target = try await builder.createOU(name: "Target", description: "d", organization: org)
            let project = try await builder.createProject(name: "Transfer", description: "d", ou: inner)
            let user = try await builder.createUser(username: "mover", email: "mover@example.com")
            try await builder.addUserToOrganization(user: user, organization: org, role: orgAdmin ? "admin" : "member")
            if !orgAdmin {
                // Give the existing destination-org gate, but no project
                // transfer permission on any ancestor folder.
                let orgResource = IAMNode(type: .organization, id: try org.requireID()).cedarUID.cedarLiteral
                let policyID = UUID()
                let prepared = try await PolicyStore.prepare(
                    id: policyID,
                    cedarText: """
                        permit(principal == User::"\(user.id!.uuidString.lowercased())",
                            action == Action::"org:update", resource == \(orgResource));
                        """,
                    ownerType: .organization, ownerID: org.requireID(), engine: app.cedarEngine, on: app.db)
                _ = try await PolicyStore.create(
                    id: policyID, name: "destination-gate", description: nil, ownerType: .organization,
                    ownerID: org.requireID(), prepared: prepared, createdBy: nil, enabled: true, on: app.db)
                try await RoleBindingService.grant(
                    principalType: .user, principalID: user.requireID(), role: .admin,
                    nodeType: .project, nodeID: project.requireID(), createdBy: nil, on: app.db)
            }
            let token = try await user.generateAPIKey(on: app.db)
            try await rebuildPolicies(app)
            try await test(
                app,
                Fixture(
                    org: org, outer: outer, inner: inner, target: target, project: project,
                    user: user, token: token))
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private func rebuildPolicies(_ app: Application) async throws {
        let version = try await PolicySetVersionService.current(on: app.db)
        await app.cedarPolicySet.rebuild(version: version, on: app.db)
    }

    private struct EditMove: Content {
        let name: String
        let organizationalUnitId: UUID
    }

    private static func move(
        _ app: Application, _ fixture: Fixture, to folder: UUID, edit: Bool
    ) async throws -> (status: HTTPStatus, reason: String) {
        var result: (HTTPStatus, String) = (.internalServerError, "")
        let path = "/api/projects/\(fixture.project.id!)" + (edit ? "" : "/transfer")
        try await app.test(edit ? .PUT : .POST, path) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            if edit {
                try req.content.encode(EditMove(name: "Renamed", organizationalUnitId: folder))
            } else {
                try req.content.encode(TransferProjectRequest(organizationId: nil, organizationalUnitId: folder))
            }
        } afterResponse: { res in
            result = (res.status, res.body.string)
        }
        return result
    }

    private func grantFolderAdmin(_ folder: OrganizationalUnit, fixture: Fixture, on app: Application) async throws {
        try await RoleBindingService.grant(
            principalType: .user, principalID: fixture.user.requireID(), role: .admin,
            nodeType: .organizationalUnit, nodeID: folder.requireID(), createdBy: nil, on: app.db)
    }

    @Test(
        "Project moves require transfer on every folder they leave, not on retained ancestors",
        arguments: [false, true])
    func leavingAncestors(edit: Bool) async throws {
        try await withFixture { app, fixture in
            let outer = IAMNode(type: .organizationalUnit, id: try fixture.outer.requireID())
            _ = try await GuardrailStore.create(
                name: "no-delete", description: nil, effect: nil, node: outer, actions: ["vm:delete"],
                principalMatch: .any, resourceMatch: .any, createdBy: nil, on: app.db)
            try await rebuildPolicies(app)
            #expect(
                try await !WhoCanService.can(
                    principalType: .user, principalID: fixture.user.requireID(), action: "vm:delete",
                    node: fixture.projectNode, app: app, on: app.db))

            let targetID = try fixture.target.requireID()
            let refused = try await Self.move(app, fixture, to: targetID, edit: edit)
            #expect(refused.status == .forbidden, "\(refused.reason)")
            #expect(refused.reason.contains("project:transfer"))
            #expect(try await Project.find(fixture.project.id, on: app.db)?.name == "Transfer")
            #expect(try await Project.find(fixture.project.id, on: app.db)?.$organizationalUnit.id == fixture.inner.id)

            try await grantFolderAdmin(fixture.inner, fixture: fixture, on: app)
            let stillRefused = try await Self.move(app, fixture, to: targetID, edit: edit)
            #expect(stillRefused.status == .forbidden, "\(stillRefused.reason)")
            #expect(stillRefused.reason.contains("project:transfer"))

            // This move leaves only Inner. The outer guardrail remains in force.
            let withinOuter = try await Self.move(app, fixture, to: outer.id, edit: edit)
            #expect(withinOuter.status == .ok, "\(withinOuter.reason)")
            #expect(try await Project.find(fixture.project.id, on: app.db)?.$organizationalUnit.id == outer.id)
            #expect(
                try await !WhoCanService.can(
                    principalType: .user, principalID: fixture.user.requireID(), action: "vm:delete",
                    node: fixture.projectNode, app: app, on: app.db))

            // Move back without leaving the outer folder, then prove a move
            // leaving both ancestors succeeds once both are authorized.
            let back = try await Self.move(app, fixture, to: fixture.inner.requireID(), edit: edit)
            #expect(back.status == .ok, "\(back.reason)")
            try await grantFolderAdmin(fixture.outer, fixture: fixture, on: app)
            let moved = try await Self.move(app, fixture, to: targetID, edit: edit)
            #expect(moved.status == .ok, "\(moved.reason)")
            #expect(try await Project.find(fixture.project.id, on: app.db)?.$organizationalUnit.id == targetID)
            #expect(
                try await WhoCanService.can(
                    principalType: .user, principalID: fixture.user.requireID(), action: "vm:delete",
                    node: fixture.projectNode, app: app, on: app.db))
        }
    }

    @Test("A guardrail on a folder two levels up can block leaving it even for an org admin")
    func ancestorCeiling() async throws {
        try await withFixture(orgAdmin: true) { app, fixture in
            let outer = IAMNode(type: .organizationalUnit, id: try fixture.outer.requireID())
            _ = try await GuardrailStore.createAuthored(
                name: "no-leaving", description: nil, node: outer,
                cedarText:
                    "forbid(principal, action == Action::\"project:transfer\", resource == \(outer.cedarUID.cedarLiteral));",
                createdBy: nil, engine: app.cedarEngine, on: app.db)
            try await rebuildPolicies(app)
            let refused = try await Self.move(app, fixture, to: fixture.target.requireID(), edit: false)
            #expect(refused.status == .forbidden, "\(refused.reason)")
            #expect(refused.reason.contains("every folder"))
            #expect(try await Project.find(fixture.project.id, on: app.db)?.$organizationalUnit.id == fixture.inner.id)
        }
    }

    @Test(
        "A folder move that changes either authorized chain while a transfer waits is refused",
        arguments: [false, true])
    func staleAncestry(destinationChanged: Bool) async throws {
        try await withFixture(orgAdmin: true) { app, fixture in
            let projectID = try fixture.project.requireID()
            let targetID = try fixture.target.requireID()
            let orgID = try fixture.org.requireID()
            let folder = try (destinationChanged ? fixture.target.requireID() : fixture.inner.requireID())
            let parent = destinationChanged ? fixture.outer.id : nil
            let key = AdvisoryLockKey.object(.projectNetwork, id: projectID)
            // Pause the transfer after authorization at the existing network
            // mutation lock, then commit a folder move before it can proceed.
            let task = try await app.db.transaction { db -> Task<(status: HTTPStatus, reason: String), any Error> in
                try await AdvisoryLock.acquireTransactionLock(key, on: db)
                let sql = try #require(db as? any SQLDatabase)
                let task = Task { try await Self.move(app, fixture, to: targetID, edit: false) }
                var waiting = false
                for _ in 0..<200 where !waiting {
                    try await Task.sleep(for: .milliseconds(25))
                    waiting =
                        try await sql.raw(
                            """
                            SELECT EXISTS (SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND NOT granted
                                AND classid = \(bind: Int(AdvisoryLockNamespace.projectNetwork.rawValue))) AS waiting
                            """
                        ).first(decodingColumn: "waiting", as: Bool.self) ?? false
                }
                #expect(waiting)
                _ = try await FolderTreeService.move(folderID: folder, organizationID: orgID, under: parent, on: app.db)
                return task
            }
            let refused = try await task.value
            #expect(refused.status == .conflict, "\(refused.reason)")
            #expect(try await Project.find(projectID, on: app.db)?.$organizationalUnit.id == fixture.inner.id)
        }
    }

    @Test("A transfer does not wait on a folder writer while holding the project row")
    func contendedTree() async throws {
        try await withFixture(orgAdmin: true) { app, fixture in
            let key = AdvisoryLockKey.object(.folderTree, id: try fixture.org.requireID())
            let targetID = try fixture.target.requireID()
            // A folder writer owns this lock until it finishes rewriting
            // descendant project paths. The transfer must refuse and retry
            // rather than wait while holding a conflicting project row lock.
            try await app.db.transaction { db in
                try await AdvisoryLock.acquireTransactionLock(key, on: db)
                let refused = try await Self.move(app, fixture, to: targetID, edit: false)
                #expect(refused.status == .conflict, "\(refused.reason)")
            }
            #expect(try await Project.find(fixture.project.id, on: app.db)?.$organizationalUnit.id == fixture.inner.id)
            let retry = try await Self.move(app, fixture, to: targetID, edit: false)
            #expect(retry.status == .ok, "\(retry.reason)")
        }
    }
}
