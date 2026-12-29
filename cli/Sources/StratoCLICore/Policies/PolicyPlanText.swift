import Foundation
import StratoAPIClient

/// What applying a set of policy files changes, for people to read.
public enum PolicyPlanText {
    public typealias Plan = Components.Schemas.AccessPolicyPlan

    public static func lines(_ plan: Plan) -> String {
        guard !plan.changes.isEmpty else {
            return
                "Set '\(plan.set)': nothing to change. \(count(plan.unchanged, "policy", "policies")) as in the files."
        }
        var lines = ["Set '\(plan.set)': \(summary(plan))"]
        for change in plan.changes {
            lines.append("")
            switch change.kind {
            case .add: lines.append("+ \(change.name)")
            case .remove: lines.append("- \(change.name)")
            case .change: lines.append("~ \(change.name)")
            case .takeOver:
                lines.append("= \(change.name)")
                lines.append("    It exists and says the same. From now on it is managed from these files.")
            }
            for field in change.fields {
                switch change.kind {
                case .add: lines.append("    \(field.field): \(text(field.after))")
                case .remove: lines.append("    \(field.field): \(text(field.before))")
                default:
                    let gone = field.before.filter { !field.after.contains($0) }
                    let new = field.after.filter { !field.before.contains($0) }
                    if !gone.isEmpty { lines.append("    - \(field.field): \(text(gone))") }
                    if !new.isEmpty { lines.append("    + \(field.field): \(text(new))") }
                }
            }
        }
        lines.append("")
        guard !plan.access.isEmpty else {
            let isTimed = plan.changes.contains { $0.fields.contains { $0.field == "until" } }
            lines.append(
                isTimed
                    ? "Nobody gains or loses a permission now, but some last for another time."
                    : "Nobody gains or loses a permission.")
            return lines.joined(separator: "\n")
        }
        lines.append("Who gains or loses access, as far as these files say:")
        for access in plan.access { lines += sentences(access) }
        if plan.moreAccess > 0 {
            lines.append("  and \(plan.moreAccess) more. Use --output json to see what each file changes.")
        }
        return lines.joined(separator: "\n")
    }

    private static func summary(_ plan: Plan) -> String {
        func number(_ kind: Components.Schemas.AccessPolicyPlanChange.KindPayload) -> Int {
            plan.changes.count { $0.kind == kind }
        }
        var parts = ["\(number(.add)) to add", "\(number(.change)) to change", "\(number(.remove)) to remove"]
        if number(.takeOver) > 0 { parts.append("\(number(.takeOver)) to take over") }
        return (parts + ["\(plan.unchanged) unchanged"]).joined(separator: ", ")
    }

    private static func sentences(_ access: Components.Schemas.AccessPolicyPlanAccess) -> [String] {
        let subject = "\(access.who ?? "everyone") on \(access._where)"
        let maybe = access.conditional ? ", under a condition" : ""
        let blocks = access.effect == .block
        return [
            (access.added, blocks ? "is blocked from" : "gains"),
            (access.removed, blocks ? "is no longer blocked from" : "loses"),
        ].filter { !$0.0.isEmpty }.map { "  \(subject) \($0.1) \(few($0.0))\(maybe)" }
    }

    private static func few(_ actions: [String]) -> String {
        guard actions.count > 6 else { return actions.joined(separator: ", ") }
        return "\(actions.count) permissions, such as \(actions.prefix(3).joined(separator: ", "))"
    }

    private static func text(_ values: [String]) -> String {
        values.joined(separator: ", ").replacingOccurrences(of: "\n", with: "\n      ")
    }

    private static func count(_ number: Int, _ one: String, _ many: String) -> String {
        "\(number) \(number == 1 ? one : many)"
    }
}
