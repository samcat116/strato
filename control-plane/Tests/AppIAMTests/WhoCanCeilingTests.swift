import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// IAM #610: `who-can` and `WhoCanService.can` reflect blocks exactly.
///
/// A grant is not the last word, because a policy can block it. These drive real
/// trees, grants, and the real engine to prove the reverse lookup marks a
/// neutralised grant `ceilinged`, names the policy that blocks, and agrees with
/// `can`.
@Suite("IAM who-can Ceiling Tests", .serialized, .postgresFixture)
final class WhoCanCeilingTests {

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

    private struct Tree {
        let org: Organization
        let project: Project
        let vm: VM
        let user: User
        var orgNode: IAMNode { IAMNode(type: .organization, id: org.id!) }
        var projectNode: IAMNode { IAMNode(type: .project, id: project.id!) }
        var vmNode: IAMNode { IAMNode(type: .virtualMachine, id: vm.id!) }
    }

    /// Org → project → VM, with `user` an org admin (so it holds every VM
    /// action a ceiling might take back).
    private func buildTree(_ app: Application, prefix: String) async throws -> Tree {
        let builder = TestDataBuilder(db: app.db)
        let org = try await builder.createOrganization(name: "\(prefix) Org")
        let project = try await builder.createProject(
            name: "\(prefix) Project", description: "d", organization: org)
        let vm = try await builder.createVM(name: "\(prefix)-vm", project: project)
        let user = try await builder.createUser(
            username: "\(prefix)-user", email: "\(prefix)@example.com")
        try await builder.addUserToOrganization(user: user, organization: org, role: "member")
        try await RoleBindingService.grant(
            principalType: .user, principalID: user.id!, role: .admin,
            nodeType: .organization, nodeID: org.id!, createdBy: nil, on: app.db)
        return Tree(org: org, project: project, vm: vm, user: user)
    }

    private func entry(_ result: WhoCanResult, for user: User) -> WhoCanEntry? {
        result.principals.first { $0.principal.type == .user && $0.principal.id == user.id }
    }

    @Test("who-can marks a grant that a policy blocks, and can() agrees")
    func blockedGrant() async throws {
        try await withApp { app in
            let tree = try await buildTree(app, prefix: "MatcherCeil")
            let block = try await saveBlock(["vm:delete"], at: tree.orgNode, on: app.db)

            let deleteResult = try await WhoCanService.whoCan(
                action: "vm:delete", node: tree.vmNode, app: app, on: app.db)
            #expect(entry(deleteResult, for: tree.user)?.ceilinged == true)
            #expect(deleteResult.ceilings.map(\.id) == [block.id])
            let canDelete = try await WhoCanService.can(
                principalType: .user, principalID: tree.user.id!, action: "vm:delete",
                node: tree.vmNode, app: app, on: app.db)
            #expect(!canDelete)

            // An action the ceiling does not cover is not ceilinged.
            let startResult = try await WhoCanService.whoCan(
                action: "vm:start", node: tree.vmNode, app: app, on: app.db)
            #expect(entry(startResult, for: tree.user)?.ceilinged == false)
            let canStart = try await WhoCanService.can(
                principalType: .user, principalID: tree.user.id!, action: "vm:start",
                node: tree.vmNode, app: app, on: app.db)
            #expect(canStart)
        }
    }

    @Test("who-can and can agree with the authorizer across a block")
    func agreesWithAuthorizer() async throws {
        try await withApp { app in
            let tree = try await buildTree(app, prefix: "Agree")
            try await saveBlock(["vm:delete"], at: tree.orgNode, on: app.db)

            for action in ["vm:delete", "vm:start", "vm:read"] {
                let can = try await WhoCanService.can(
                    principalType: .user, principalID: tree.user.id!, action: action,
                    node: tree.vmNode, app: app, on: app.db)
                let decision = try await IAMAuthorizer.authorize(
                    userID: tree.user.id!, action: action, node: tree.vmNode,
                    context: IAMCheckContext(path: "/test", method: "GET", requestID: nil),
                    state: .detached, app: app, db: app.db)
                #expect(can == decision.allowed, "disagreement on \(action)")
            }
        }
    }
}
