import Vapor

/// Patterns that name actions in what a credential is restricted to: exact ones
/// (`vm:read`), a whole service (`vm:*`) or everything (`*`). A wildcard keeps
/// covering the actions that a later version adds.
enum ActionPatterns {
    /// Matches every action, present and future.
    static let wildcard = "*"

    /// Whether the patterns cover `action`.
    static func cover(_ patterns: [String], action: String) -> Bool {
        patterns.contains { pattern in
            if pattern == wildcard { return true }
            guard pattern.hasSuffix(":*") else { return IAMRoleRegistry.covers([pattern], action) }
            return action.hasPrefix(String(pattern.dropLast(1)))
        }
    }

    /// Checks patterns and puts them in one order. An exact action must exist and a
    /// prefix must name a real service, so that a typo can't pass as a restriction.
    static func canonicalize(_ patterns: [String]) throws -> [String] {
        if patterns.contains(wildcard) { return [wildcard] }
        for pattern in patterns {
            if pattern.hasSuffix(":*") {
                let service = String(pattern.dropLast(2))
                guard IAMRoleRegistry.actionServices.contains(service) else {
                    throw Abort(.badRequest, reason: "Unknown action service '\(service)' in pattern '\(service):*'.")
                }
            } else {
                guard IAMRoleRegistry.allActions.contains(pattern) else {
                    throw Abort(
                        .badRequest,
                        reason: IAMRoleRegistry.retiredActions.contains(pattern)
                            ? IAMRoleRegistry.retiredActionReason(pattern)
                            : "Unknown action '\(pattern)'. Use an action from the role registry, 'service:*', or '*'.")
                }
            }
        }
        return Array(Set(patterns)).sorted()
    }
}
