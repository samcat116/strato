import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// The forward check *is* the enforcement decision.
///
/// `WhoCanService.can` answers through `IAMDecisionEngine` — the same
/// evaluator, over the same compiled policy set, that `IAMAuthorizer` enforces
/// with — so agreement is by construction. These tests pin the places where
/// the old hand-walked bindings model used to *disagree* with enforcement
/// (authored permits, conditioned bindings, platform permits for machine
/// principals), plus the two seams that deliberately sit outside the
/// evaluator: principals that could never reach it, and group principals.
@Suite("IAM who-can Evaluator Agreement Tests", .serialized, .postgresFixture)
final class WhoCanEvaluatorAgreementTests {

    private func withApp(_ test: (Application) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            TestFixtureDiagnostics.shared.configuring(app)
            try await configure(app)
            TestFixtureDiagnostics.shared.running(app)
            try await test(app)
        } catch {
            TestFixtureDiagnostics.shared.report(error, on: app)
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private struct Tree {
        let org: Organization
        let project: Project
        let vm: VM
        var orgNode: IAMNode { IAMNode(type: .organization, id: org.id!) }
        var projectNode: IAMNode { IAMNode(type: .project, id: project.id!) }
        var vmNode: IAMNode { IAMNode(type: .virtualMachine, id: vm.id!) }
    }

    private func buildTree(_ app: Application, prefix: String) async throws -> Tree {
        let builder = TestDataBuilder(db: app.db)
        let org = try await builder.createOrganization(name: "\(prefix) Org")
        let project = try await builder.createProject(
            name: "\(prefix) Project", description: "d", organization: org)
        let vm = try await builder.createVM(name: "\(prefix)-vm", project: project)
        return Tree(org: org, project: project, vm: vm)
    }

    /// Recompile the policy set against the current database (store writes in
    /// these tests do not bump the version, so drive the rebuild directly).
    private func rebuild(_ app: Application) async throws {
        let version = try await PolicySetVersionService.current(on: app.db)
        await app.cedarPolicySet.rebuild(version: version, on: app.db)
    }

    private func authorizerAllows(
        _ app: Application, principal: IAMPrincipal, action: String, node: IAMNode
    ) async throws -> Bool {
        let decision = try await IAMAuthorizer.authorize(
            principal: principal, action: action, node: node,
            context: IAMCheckContext(path: "/test", method: "GET", requestID: nil),
            state: .detached, app: app, db: app.db)
        return decision.allowed
    }

    @Test("A policy with a condition counts in can() where the condition holds, and who-can says that it has one")
    func conditionAgreement() async throws {
        try await withApp { app in
            let tree = try await buildTree(app, prefix: "CondAgree")
            let user = try await TestDataBuilder(db: app.db).createUser(
                username: "cond-agree", email: "cond-agree@example.com")
            let principal = IAMPrincipal.user(try user.requireID())
            for (action, environment) in [("vm:delete", "development"), ("vm:start", "production")] {
                try await savePolicy(
                    "\(environment)-only", .allow, [action], who: [principal],
                    at: [IAMNode(type: .project, id: tree.project.id!)],
                    when: "resource has environment && resource.environment == \"\(environment)\"", on: app.db)
            }
            try await rebuild(app)

            for (action, expected) in [("vm:delete", true), ("vm:start", false)] {
                let can = try await WhoCanService.can(
                    principalType: .user, principalID: principal.id, action: action,
                    node: tree.vmNode, app: app, on: app.db)
                #expect(can == expected, "\(action)")
                let enforced = try await authorizerAllows(app, principal: principal, action: action, node: tree.vmNode)
                #expect(enforced == expected, "\(action)")
            }
        }
    }

    @Test("A machine principal with no grant is denied a network read, and who-can agrees")
    func machinePrincipalUngrantedNetworkAgreement() async throws {
        try await withApp { app in
            let tree = try await buildTree(app, prefix: "MachineNet")
            let account = ServiceAccount(name: "net-reader", projectID: tree.project.id!)
            try await account.save(on: app.db)
            let network = try await TestDataBuilder(db: app.db).createNetwork(
                name: "agree-net", project: tree.project, subnet: "10.95.0.0/24", gateway: "10.95.0.1")
            let node = IAMNode(type: .network, id: network.id!)

            // No binding anywhere. Global networks — and the principal-unscoped
            // permit that made them world-readable — are gone (issue #765), so
            // reading one now takes a grant like any other project resource.
            let can = try await WhoCanService.can(
                principalType: .serviceAccount, principalID: account.id!, action: "network:read",
                node: node, app: app, on: app.db)
            let enforced = try await authorizerAllows(
                app, principal: .serviceAccount(account.id!), action: "network:read", node: node)
            #expect(!enforced)
            #expect(can == enforced)
        }
    }

    @Test("A principal that cannot reach the evaluator answers false, whatever it was granted")
    func unreachablePrincipalsAnswerFalse() async throws {
        try await withApp { app in
            let builder = TestDataBuilder(db: app.db)
            let tree = try await buildTree(app, prefix: "Unreachable")

            func canWithGrant(_ type: IAMPrincipalType, _ id: UUID) async throws -> Bool {
                try await RoleBindingService.grant(
                    principalType: type, principalID: id, role: .viewer,
                    nodeType: .project, nodeID: tree.project.id!, createdBy: nil, on: app.db)
                try await rebuild(app)
                return try await WhoCanService.can(
                    principalType: type, principalID: id, action: "vm:read",
                    node: tree.vmNode, app: app, on: app.db)
            }

            // Nobody can authenticate as a row that does not exist.
            for type in [IAMPrincipalType.user, .serviceAccount, .workload] {
                let can = try await canWithGrant(type, UUID())
                #expect(!can, "unknown \(type.rawValue) must answer false")
            }

            // A disabled user cannot act on anything it still holds.
            let account = try await builder.createUser(
                username: "agree-disabled", email: "agree-disabled@example.com")
            #expect(try await canWithGrant(.user, account.id!))
            account.disabledAt = Date()
            try await account.save(on: app.db)
            #expect(try await !canWithGrant(.user, account.id!))
        }
    }

    @Test("An action the schema does not apply to the node answers false instead of erroring")
    func inapplicableActionAnswersFalse() async throws {
        try await withApp { app in
            let tree = try await buildTree(app, prefix: "Inapplicable")
            let builder = TestDataBuilder(db: app.db)
            let member = try await builder.createUser(
                username: "inapp-member", email: "inapp-member@example.com")
            try await builder.addUserToOrganization(user: member, organization: tree.org)

            // org:read applies to organizations, not VMs. No real request can
            // pose this pair, so the query surfaces answer the fail-closed
            // "no" — before the applicability gate this was a
            // request-validation 500 out of the who-can ceiling pass.
            let can = try await WhoCanService.can(
                principalType: .user, principalID: member.id!, action: "org:read",
                node: tree.vmNode, app: app, on: app.db)
            #expect(!can)

            // The reverse lookup still enumerates membership along the chain
            // without erroring, and marks nothing ceilinged (nothing forbids).
            let result = try await WhoCanService.whoCan(
                action: "org:read", node: tree.vmNode, app: app, on: app.db)
            let entry = result.principals.first {
                $0.principal.id == member.id && $0.source == .orgMembership
            }
            #expect(entry != nil)
            #expect(entry?.ceilinged == false)
        }
    }

    @Test("A group principal answers from its bindings, minus what a block takes")
    func groupPrincipalPath() async throws {
        try await withApp { app in
            let tree = try await buildTree(app, prefix: "GroupPath")
            let builder = TestDataBuilder(db: app.db)
            let group = try await builder.createGroup(
                name: "group-path", description: "d", organization: tree.org)
            try await RoleBindingService.grant(
                principalType: .group, principalID: group.id!, role: .editor,
                nodeType: .organization, nodeID: tree.org.id!, createdBy: nil, on: app.db)

            let canStart = try await WhoCanService.can(
                principalType: .group, principalID: group.id!, action: "vm:start",
                node: tree.vmNode, app: app, on: app.db)
            #expect(canStart)
            let canSetPolicy = try await WhoCanService.can(
                principalType: .group, principalID: group.id!, action: "iam:setPolicy",
                node: tree.vmNode, app: app, on: app.db)
            #expect(!canSetPolicy, "editor does not grant iam:setPolicy")

            try await saveBlock(
                ["vm:start"], at: tree.orgNode, who: [IAMPrincipal(type: .group, id: group.id!)], on: app.db)
            try await rebuild(app)

            let ceilinged = try await WhoCanService.can(
                principalType: .group, principalID: group.id!, action: "vm:start",
                node: tree.vmNode, app: app, on: app.db)
            #expect(!ceilinged)
        }
    }
}
