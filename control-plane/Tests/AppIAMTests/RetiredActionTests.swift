import Fluent
import Foundation
import Testing
import Vapor

import AppTestSupport
@testable import App

/// Actions the vocabulary used to offer although nothing checked them
/// (STR-410). New policy cannot name one, and stored policy that already does
/// must keep working: the cache drops a row that fails validation, so an
/// undeclared action would take the live actions beside it down too.
@Suite("Retired IAM Action Tests", .serialized, .postgresFixture)
struct RetiredActionTests {

    @Test("A retired action is declared, but offered by no role and no catalog")
    func retiredActionsAreDeclaredOnly() {
        let declared = Set(CedarSchemaBuilder.actionDecls().map(\.name))
        for action in IAMRoleRegistry.retiredActions {
            #expect(declared.contains(action))
            #expect(!IAMRoleRegistry.allActions.contains(action))
            #expect(IAMRoleRegistry.roles(granting: action).isEmpty)
        }
    }

    @Test("A stored policy that names a retired action keeps working, also in its condition")
    func storedPolicyKeepsWorking() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Retired Org")
            let project = try await builder.createProject(name: "P", description: "", organization: organization)
            let vm = try await builder.createVM(name: "vm", project: project)
            let user = try await builder.createUser(username: "auditor", email: "auditor@example.com")
            let principal = IAMPrincipal.user(try user.requireID())
            let place = IAMNode(type: .organization, id: try organization.requireID())

            // Written straight to the store, as an earlier release left them.
            try await saveAllow(["vm:list", "vm:read"], to: principal, at: place, on: app.db)
            let conditional = try await savePolicy(
                "conditional", .allow, ["vm:list", "vm:start"], who: [principal], at: [place],
                when: #"action in [Action::"vm:start", Action::"vm:list"]"#, on: app.db)

            let version = try await PolicySetVersionService.current(on: app.db)
            await app.cedarPolicySet.rebuild(version: version, on: app.db)
            let built = try #require(await app.cedarPolicySet.current)
            #expect(built.conditionalPolicies.keys.contains(conditional.id!))
            for (action, expected) in [("vm:read", true), ("vm:start", true), ("vm:delete", false)] {
                let allowed = try await WhoCanService.can(
                    principalType: .user, principalID: principal.id, action: action,
                    node: IAMNode(type: .virtualMachine, id: vm.requireID()), app: app, on: app.db)
                #expect(allowed == expected, "\(action)")
            }
        }
    }

    @Test("Limiting a credential sheds retired actions beside live ones")
    func writesShedRetiredActions() throws {
        let restriction = try CredentialRestriction.validated(
            actions: ["vm:read", "vm:list"], nodeType: nil, nodeID: nil)
        #expect(restriction.actions == ["vm:read"])
        let readOnly = try CredentialRestriction.validated(
            actions: ["read", "vm:list"], nodeType: nil, nodeID: nil)
        #expect(readOnly == .readOnly)
    }

    @Test("A credential limited to nothing but retired actions is refused")
    func writesRefuseRetiredActions() {
        // Shedding everything would leave no restriction at all.
        for refused in [
            { _ = try CredentialRestriction.validated(actions: ["vm:list"], nodeType: nil, nodeID: nil) },
            { _ = try ActionPatterns.canonicalize(["vm:read", "vm:list"]) },
        ] {
            let error = #expect(throws: Abort.self) { try refused() }
            #expect(error?.status == .badRequest && error?.reason.contains("retired") == true)
        }
    }
}
