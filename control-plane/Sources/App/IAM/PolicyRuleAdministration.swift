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
    func requireRuleAdministration(at node: IAMNode, write: Bool, _ deniedReason: String) async throws {
        guard try await !ruleAdministration(of: [node], write: write).isEmpty else {
            throw Abort(.forbidden, reason: deniedReason)
        }
    }

    /// The nodes among these where the caller may read or change existing rules,
    /// asked together.
    func ruleAdministration(of nodes: some Collection<IAMNode>, write: Bool) async throws -> Set<IAMNode> {
        let action = write ? "iam:setPolicy" : "iam:readPolicy"
        var allowed = try await canFilter(action, on: Array(Set(nodes)))
        let rest = Set(nodes).subtracting(allowed)
        guard !rest.isEmpty else { return allowed }

        let chains = try await IAMResourceTree.resolve(Array(rest), cache: iamCache, on: db)
        let above = Set(chains.values.flatMap { $0.chain.dropFirst() })
        let administered = try await canFilter(action, on: Array(above))
        allowed.formUnion(
            rest.filter { chains[$0]?.chain.dropFirst().contains(where: administered.contains) == true })
        if allowed.count < Set(nodes).count, try await can("platform:manageRules", on: .platform) {
            return Set(nodes)
        }
        return allowed
    }
}
