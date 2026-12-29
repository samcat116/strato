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
        let action = write ? "iam:setPolicy" : "iam:readPolicy"
        if try await can(action, on: node) { return }
        for container in try await IAMResourceTree.ancestors(of: node, on: db).dropFirst() {
            if try await can(action, on: container) { return }
        }
        guard try await can("platform:manageRules", on: .platform) else {
            throw Abort(.forbidden, reason: deniedReason)
        }
    }
}
