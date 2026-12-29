import Foundation
import Testing

@testable import App

/// IAM phase 3 (issue #480): assembly of the static (platform + role)
/// policies. The guardrail forbids render in `GuardrailRendering` and are
/// pinned by `GuardrailRenderingTests`.
@Suite("Cedar Policy Assembly Tests")
struct CedarPolicyAssemblyTests {

    // MARK: - Static policies

    private var seededDescriptors: [RoleDescriptor] {
        IAMRole.allCases.map { role in
            let actions = IAMRoleRegistry.actions(for: role).sorted()
            return RoleDescriptor(
                id: role.seededID,
                name: role.rawValue,
                cedarText: RoleDescriptor.canonicalPermitText(id: role.seededID, actions: actions),
                actions: actions
            )
        }
    }

    @Test("Static set carries the platform permits and one policy per role row")
    func staticPolicies() {
        let text = CedarPolicyAssembler.staticPolicyText(roles: seededDescriptors)

        #expect(text.contains("@id(\"platform-system-admin\")"))
        #expect(text.contains("when { principal.systemAdmin };"))
        // The one principal-unscoped permit — global networks were readable by
        // everyone — is gone with global networks (issue #765).
        #expect(!text.contains("platform-open-network-read"))
        #expect(text.contains("@id(\"org-membership\")"))
        #expect(text.contains("action in [Action::\"org:read\", Action::\"project:create\"]"))
        #expect(text.contains("when { resource in principal.memberOfOrgs };"))

        for role in seededDescriptors {
            #expect(text.contains("@id(\"\(role.policyID)\")"))
            #expect(text.contains("context.grants[\"\(role.grantsUsersField)\"]"))
            #expect(text.contains("context.grants[\"\(role.grantsGroupsField)\"]"))
        }

        // Tier separation: the static set carries exactly three forbids — the
        // tier-1 cross-tenant agent interlock, the credential restriction
        // (STR-115) and the one for every policy that blocks (#2002). Guardrail
        // forbids stay tier 2, so a fourth `forbid` appearing here means one leaked into the static set.
        #expect(text.components(separatedBy: "forbid").count - 1 == 3)
        #expect(text.contains("@id(\"policies-block\")"))
        #expect(text.contains("@id(\"platform-agent-foreign-workloads\")"))
        #expect(text.contains("@id(\"credential-restriction\")"))
        #expect(text.contains("when { context has credentialRestricted && context.credentialRestricted };"))
    }

    @Test("Role rows compile verbatim under their policy id; empty text compiles to no permit")
    func rolePolicyAssembly() {
        let live = RoleDescriptor(
            id: UUID(),
            name: "auditor",
            cedarText: RoleDescriptor.canonicalPermitText(id: UUID(), actions: ["vm:read", "vm:list"]),
            actions: ["vm:list", "vm:read"]
        )
        let empty = RoleDescriptor(id: UUID(), name: "pending", cedarText: "", actions: [])

        let policies = CedarPolicyAssembler.staticPolicies(roles: [live, empty])
        #expect(policies.contains { $0.id == live.policyID && $0.text == live.cedarText })
        #expect(!policies.contains { $0.id == empty.policyID })
    }

    @Test("Role policy order is deterministic across input orderings")
    func rolePolicyDeterministicOrdering() {
        let forward = CedarPolicyAssembler.staticPolicyText(roles: seededDescriptors)
        let reversed = CedarPolicyAssembler.staticPolicyText(roles: seededDescriptors.reversed())
        #expect(forward == reversed)
    }
}
