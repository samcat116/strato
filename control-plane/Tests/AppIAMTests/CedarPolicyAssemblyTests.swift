import Foundation
import Testing

@testable import App

/// IAM phase 3 (issue #480): assembly of the policies that every installation has.
@Suite("Cedar Policy Assembly Tests")
struct CedarPolicyAssemblyTests {

    @Test("The fixed set holds the platform's policies and the two that decide from the rows")
    func staticPolicies() {
        let policies = CedarPolicyAssembler.staticPolicies
        #expect(
            policies.map(\.id) == [
                "platform-system-admin", "platform-user-self", "platform-agent-foreign-workloads", "org-membership",
                CedarCheckDecision.credentialRestrictionPolicyID, "policies-allow", "policies-block",
            ])
        for policy in policies { #expect(policy.text.contains("@id(\"\(policy.id)\")")) }

        let text = policies.map(\.text).joined(separator: "\n")
        #expect(text.contains("principal is ServiceAccount && principal has systemAdmin && principal.systemAdmin"))
        #expect(text.contains("action in [Action::\"org:read\", Action::\"project:create\"]"))
        #expect(text.contains("when { resource in principal.memberOfOrgs };"))
        #expect(text.contains("when { context has credentialRestricted && context.credentialRestricted };"))

        // The cross-tenant agent interlock, the credential restriction (STR-115) and
        // the one for every policy that blocks (#2002).
        #expect(text.components(separatedBy: "forbid").count - 1 == 3)
    }
}
