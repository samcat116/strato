import Fluent
import Foundation
import Vapor

/// `App convert-rules` shows which policy each custom role, guardrail and custom
/// policy becomes. With `--apply`, it makes those policies (#2011).
struct ConvertRulesCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Flag(name: "apply", help: "Make the policies and remove the rules they replace")
        var apply: Bool
    }

    /// Something in the way, which ends the command with an error.
    struct AccessWouldChange: Error, CustomStringConvertible {
        let count: Int
        var description: String {
            "\(count) answer(s) would change, so nothing was converted. This is a bug: please report the lines above"
        }
    }

    var help: String {
        "Show which policy each custom role, guardrail and custom policy becomes. With --apply, convert them. "
            + "Update every control plane first."
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let app = context.application
        let console = context.console
        let report = try await RuleConversion.run(apply: signature.apply, app: app)
        guard !report.items.isEmpty else {
            console.print("There are no custom roles, guardrails or custom policies.")
            return
        }

        for item in report.items {
            console.print("\(item.rule.kind.rawValue) '\(item.rule.name)'\t\(item.rule.id.uuidString)")
            for line in Self.lines(item, name: report.names[item.rule]) { console.print("    \(line)") }
        }
        let kept = report.items.count { if case .byHand = $0.outcome { true } else { false } }
        let converted = report.items.count - kept

        for difference in report.differences.prefix(50) {
            console.print(
                "CHANGES\t\(difference.principal.subject)\t\(difference.action)\t"
                    + "\(difference.node.type.rawValue) \(difference.node.id.uuidString)\t"
                    + (difference.wasAllowed ? "allowed before, refused after" : "refused before, allowed after"))
        }
        guard report.differences.isEmpty else { throw AccessWouldChange(count: report.differences.count) }

        console.print("Compared \(report.compared) answers about who can do what. None changes.")
        if kept > 0 {
            console.print("\(kept) need(s) you: the lines with BY HAND say what to do. They keep working until then.")
        }
        if signature.apply {
            console.print("Converted \(converted) of \(report.items.count).")
        } else if converted > 0 {
            console.print(
                "Nothing was changed. Run this with --apply to convert \(converted) of \(report.items.count), "
                    + "once every control plane runs this version: older ones don't know what these policies allow.")
        }
    }

    static func lines(_ item: RuleConversion.Item, name: String?) -> [String] {
        func condition(_ text: String?) -> [String] {
            text.map { ["when: " + $0.replacingOccurrences(of: "\n", with: " ")] } ?? []
        }
        switch item.outcome {
        case .copied(let ids, let permissions, let when):
            return ["copied into \(ids.count) \(ids.count == 1 ? "policy" : "policies")"]
                + ["permissions: \(permissions.joined(separator: ", "))"] + condition(when)
        case .policy(let draft, _, _, _):
            let who =
                draft.everyone ? "everyone" : draft.names.who.map(\.subject).sorted().joined(separator: ", ")
            let places = draft.names.places.map { "\($0.type.rawValue) \($0.id.uuidString)" }.sorted()
            return [
                "becomes the policy '\(name ?? draft.name)'",
                "\(draft.effect == .allow ? "allow" : "block"): \(draft.permissions.joined(separator: ", "))",
                "who: \(who)", "where: \(places.joined(separator: ", "))",
            ] + condition(draft.condition)
        case .nothing(let reason): return ["REMOVED: \(reason)"]
        case .byHand(let reason): return ["BY HAND: \(reason)"]
        }
    }
}
