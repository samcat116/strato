import Fluent
import Vapor

/// Who may read, change and remove a rule that already exists: a guardrail or an
/// authored policy.
///
/// A rule can forbid `iam:setPolicy` at its own node to everyone but its author,
/// and a forbid beats every permit. Asking only at that node would let a project
/// admin lock out the organization's admins and system admins, with no way back
/// except the database (#1946). A rule reaches no higher than the node it belongs
/// to, though. So whoever may do the same at a node above it can always manage
/// it, and system admins, who stand above the organizations, decide on the
/// platform node.
///
/// This is only for rules that exist. Writing a new one asks at its node alone:
/// what stands in the way there can be removed first.
extension Request {
    /// Which of these nodes an action is allowed on, with this credential.
    typealias RuleQuestion = (String, [IAMNode], IAMRequestAuthState) async throws -> Set<IAMNode>

    func requireRuleAdministration(at node: IAMNode, write: Bool, _ deniedReason: String) async throws {
        guard try await !ruleAdministration(of: [node], write: write).isEmpty else {
            throw try await refusal(of: Self.ruleAction(at: node, write: write), on: node, deniedReason)
        }
    }

    /// The nodes among these where the caller may read or change existing rules,
    /// asked together.
    ///
    /// - Parameter asking: how to ask. The default writes each answer to the
    ///   decision log.
    func ruleAdministration(
        of nodes: some Collection<IAMNode>, write: Bool,
        asking: RuleQuestion? = nil
    ) async throws -> Set<IAMNode> {
        let ask = asking ?? { try await self.canFilter($0, on: $1, state: $2) }
        var nodes = Set(nodes)
        if nodes.remove(.platform) != nil {
            // The policies that make people system admins. Nothing stands above.
            let platform = try await ask(Self.ruleAction(at: .platform, write: write), [.platform], iamAuthState)
            return nodes.isEmpty
                ? platform : platform.union(try await ruleAdministration(of: nodes, write: write, asking: asking))
        }
        // Asked even about nothing, so that an empty list counts as decided.
        var allowed = try await ask(write ? "iam:setPolicy" : "iam:readPolicy", Array(nodes), iamAuthState)
        let rest = nodes.subtracting(allowed)
        guard !rest.isEmpty else { return allowed }

        allowed.formUnion(try await rulesRecoverable(at: rest, write: write, asking: ask))
        // This is a distinct platform operation, with its own credential check.
        if allowed.count < nodes.count,
            try await !ask("platform:manageRules", [.platform], iamAuthState).isEmpty
        {
            return nodes
        }
        return allowed
    }

    private static func ruleAction(at node: IAMNode, write: Bool) -> String {
        if node == .platform { return write ? "platform:manageSystemAdmins" : "platform:readSystemAdmins" }
        return write ? "iam:setPolicy" : "iam:readPolicy"
    }
}
