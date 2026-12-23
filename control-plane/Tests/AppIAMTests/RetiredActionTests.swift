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

    @Test("A stored role and a stored guardrail that name a retired action still compile")
    func storedPolicyKeepsWorking() async throws {
        try await withTestApp { app in
            let organization = try await TestDataBuilder(db: app.db).createOrganization(name: "Retired Org")
            let organizationID = try organization.requireID()

            // Written straight to the store, as an earlier release left them.
            let roleID = UUID()
            try await IAMRoleDefinition(
                id: roleID, name: "vm-auditor",
                ownerType: .organization, ownerID: organizationID,
                cedarText: RoleDescriptor.canonicalPermitText(id: roleID, actions: ["vm:read", "vm:list"]),
                actions: ["vm:list", "vm:read"], managed: false
            ).create(on: app.db)
            let guardrail = try await GuardrailStore.create(
                name: "no-deletes", description: nil, effect: nil,
                node: IAMNode(type: .organization, id: organizationID),
                actions: ["vm:delete"], principalMatch: .any, resourceMatch: .any,
                createdBy: nil, on: app.db)
            guardrail.actions = ["vm:delete", "vm:list"]
            try await guardrail.save(on: app.db)

            let version = try await PolicySetVersionService.bump(reason: "test", on: app.db)
            await app.cedarPolicySet.rebuild(version: version, on: app.db)
            let built = try #require(await app.cedarPolicySet.current)
            #expect(built.version == version)
            #expect(built.roleIDs.contains(roleID))
            #expect(built.skippedRolePolicies.isEmpty)
            #expect(built.guardrailCount == 1)
            #expect(built.skippedGuardrails.isEmpty)
        }
    }

    @Test("Writing a role or a credential sheds retired actions beside live ones")
    func writesShedRetiredActions() throws {
        let prepared = try RoleStore.prepare(
            id: UUID(), actions: ["vm:read", "vm:list"], cedarText: nil,
            existingRoles: RoleDescriptor.seededDefaults(), engine: SwiftCedarEngine())
        #expect(prepared.actions == ["vm:read"])

        let restriction = try CredentialRestriction.validated(
            actions: ["vm:read", "vm:list"], nodeType: nil, nodeID: nil)
        #expect(restriction.actions == ["vm:read"])
        let readOnly = try CredentialRestriction.validated(
            actions: ["read", "vm:list"], nodeType: nil, nodeID: nil)
        #expect(readOnly == .readOnly)
    }

    @Test("Policy naming only retired actions is refused, and so is any guardrail naming one")
    func writesRefuseRetiredActions() {
        // Shedding everything would leave an empty role, or a credential with
        // no restriction at all.
        #expect(throws: CedarRoleTextError.unknownAction("vm:list")) {
            try RoleStore.prepare(
                id: UUID(), actions: ["vm:list"], cedarText: nil,
                existingRoles: RoleDescriptor.seededDefaults(), engine: SwiftCedarEngine())
        }
        #expect(throws: GuardrailError.unknownAction("vm:list")) {
            try CredentialRestriction.validated(actions: ["vm:list"], nodeType: nil, nodeID: nil)
        }
        // A ceiling must not quietly lose part of what its author asked for.
        #expect(throws: GuardrailError.unknownAction("vm:list")) {
            try GuardrailActions.canonicalize(["vm:read", "vm:list"])
        }
        #expect(GuardrailError.unknownAction("vm:list").reason.contains("retired"))
    }
}
