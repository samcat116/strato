import Foundation

// IAM phase 3 (issue #480): assembly of the Cedar policy set.
//
// The compiled set holds the platform's own policies, the two fixed ones that
// decide from the rows of policies (`CedarPolicyMatches`), and one for each
// policy with a condition. Everything else about a policy is data, read
// per-request from Postgres and delivered by the entity-slice loader, which is
// why changing it needs no cache invalidation (docs/architecture/iam.md).

/// One policy of the compiled set, with the id the engine registers it under.
///
/// The id travels *next to* the text, not only as the `@id` annotation inside
/// it: Cedar's set parser assigns positional `policy0`-style ids and treats
/// `@id` as an ordinary annotation, so a set parsed as one blob could never
/// name `platform-system-admin` or `policy-<id>` in a decision. The engine parses
/// each policy individually with this id instead (the annotation stays in the
/// text for human readers of the assembled set).
struct CedarPolicySource: Equatable, Sendable {
    let id: String
    let text: String
}

enum CedarPolicyAssembler {
    /// Whether a policy made the caller system admin (`SystemAdmins`).
    private static let isSystemAdmin = """
        (principal is User && principal.systemAdmin)
            || (principal is ServiceAccount && principal has systemAdmin && principal.systemAdmin)
        """

    /// The policies that are the same in every installation: the platform's own
    /// and the two that decide from the rows. Every policy carries an `@id` so
    /// decision logs (#481) can name what decided.
    static let staticPolicies: [CedarPolicySource] = {
        var policies: [CedarPolicySource] = []

        // The system-admin bypass as a tier-1 platform policy — the design's
        // replacement for today's middleware short-circuit, so it flows
        // through the evaluator and shows up in decision logs. Scoped to
        // the principal types that a policy can make system admin
        // (`SystemAdmins.principalTypes`): workloads don't carry the attribute, so
        // an unscoped `principal.…` access would fail strict validation in their
        // request environments. Org membership below is for users only.
        policies.append(
            CedarPolicySource(
                id: "platform-system-admin",
                text: """
                    @id("platform-system-admin")
                    permit (principal, action, resource)
                    when { \(isSystemAdmin) };
                    """))

        // The identity plane: a user reaches their own record. Before this,
        // `UserController` spelled the same rule as
        // `currentUser.isSystemAdmin || currentUser.id == userID` — a check
        // the evaluator never saw. As a tier-1 permit the self half is here
        // and the admin half is `platform-system-admin` above, so reading or
        // deleting a user record is an ordinary logged decision rather than an
        // `isSystemAdmin ||` disjunction the evaluator never saw.
        let selfActions = IAMRoleRegistry.identityActions.sorted()
            .map { "Action::\(CedarText.stringLiteral($0))" }
            .joined(separator: ", ")
        policies.append(
            CedarPolicySource(
                id: "platform-user-self",
                text: """
                    @id("platform-user-self")
                    permit (principal is User, action in [\(selfActions)], resource is User)
                    when { principal == resource };
                    """))

        // Cross-tenant safety interlock, previously `requireNoForeignWorkloads`
        // in `AgentController`: while an agent hosts another organization's
        // VMs, sandboxes, or volumes, a delegated org admin holding
        // `agent:manage` must not force it offline, deregister it, or restart
        // it into an update — any of which takes down or strands workloads
        // belonging to a tenant they have no authority over. Only a system
        // admin may, which is why this forbid excludes them explicitly: a
        // `forbid` beats every `permit` in Cedar, `platform-system-admin`
        // included. It covers service accounts and workloads too.
        //
        // The `has` guard is what makes the attribute optional-by-action: the
        // loader computes the inventory only for these actions, so an agent
        // read (fleet listing) never pays for it and never matches here.
        let guardedAgentActions = IAMRoleRegistry.agentForeignWorkloadGuardedActions.sorted()
            .map { "Action::\(CedarText.stringLiteral($0))" }
            .joined(separator: ", ")
        policies.append(
            CedarPolicySource(
                id: "platform-agent-foreign-workloads",
                text: """
                    @id("platform-agent-foreign-workloads")
                    forbid (principal, action in [\(guardedAgentActions)], resource is Agent)
                    when {
                        resource has hostsForeignWorkloads
                        && resource.hostsForeignWorkloads
                        && !(\(isSystemAdmin))
                    };
                    """))

        // Bare org membership grants `org:read` + `project:create` — nothing
        // else. `resource in principal.memberOfOrgs` covers both the org
        // itself and a folder beneath it (the entity slice carries the parent
        // chain), matching "anywhere in the org" for project creation.
        let membershipActions = IAMRoleRegistry.membershipDerivedActions.sorted()
            .map { "Action::\(CedarText.stringLiteral($0))" }
            .joined(separator: ", ")
        policies.append(
            CedarPolicySource(
                id: "org-membership",
                text: """
                    @id("org-membership")
                    permit (principal is User, action in [\(membershipActions)], resource)
                    when { resource in principal.memberOfOrgs };
                    """))

        // The credential's own ceiling (STR-115). API keys and CLI sessions
        // used to be gated by a middleware that read the HTTP method and never
        // consulted the evaluator — a second authorization system, invisible to
        // the decision log and unreachable by policies. Here the credential's
        // restriction is just a forbid: the intersection `bindings ∩
        // restriction` falls out of Cedar's "forbid beats permit" rule, a
        // restricted system admin is bound like anyone else, and the refusal
        // names a policy id like every other decision.
        //
        // The `when` is a single boolean because the restriction's *vocabulary*
        // (action patterns, a subtree) is richer than Cedar's context types
        // conveniently express, so it is matched in Swift
        // (`CredentialRestriction.permits`).
        // The slice loader computes it per check; this policy is what makes the
        // answer binding.
        policies.append(
            CedarPolicySource(
                id: CedarCheckDecision.credentialRestrictionPolicyID,
                text: """
                    @id("\(CedarCheckDecision.credentialRestrictionPolicyID)")
                    forbid (principal, action, resource)
                    when { context has credentialRestricted && context.credentialRestricted };
                    """))

        policies += CedarPolicyMatches.fixedPolicies

        return policies
    }()
}
