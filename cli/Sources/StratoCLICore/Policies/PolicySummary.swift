import Foundation
import StratoAPIClient

/// Policies in words, for the terminal.
public enum PolicySummary {
    public typealias Policy = Components.Schemas.AccessPolicy
    public typealias Preview = Components.Schemas.AccessPolicyPreview

    /// How a type is written in a reference: `vm/web-1`.
    static func short(_ type: String) -> String {
        switch type {
        case "virtual_machine": "vm"
        case "organizational_unit": "folder"
        case "organization": "org"
        default: type
        }
    }

    /// A name that the same commands take: `vm/billing/web-1`.
    static func reference(_ type: String, _ name: String?, _ id: String, _ project: String?) -> String {
        guard let name else { return "\(short(type))/\(id)" }
        return ([short(type)] + [project].compactMap { $0 } + [name]).joined(separator: "/")
    }

    private static func reference(_ principal: Components.Schemas.AccessPolicyNamedPrincipal) -> String {
        reference(principal._type.rawValue, principal.name, principal.id, principal.project)
    }

    static func who(_ policy: Policy) -> String {
        if policy.everyone { return "everyone" }
        return policy.who.map(reference).joined(separator: ", ")
    }

    static func places(_ policy: Policy) -> String {
        var places = policy._where.map { place in
            let labels = (place.labels ?? []).map(PolicyLabel.text) + (place.sameLabels ?? []).map { "same \($0)" }
            return reference(place._type.rawValue, place.name, place.id, place.project)
                + (labels.isEmpty ? "" : " with \(labels.joined(separator: " and "))")
        }
        if policy.hiddenPlaces > 0 { places.append("\(policy.hiddenPlaces) you can't see") }
        return places.joined(separator: ", ")
    }

    static func permissions(_ policy: Policy) -> String {
        if let role = policy.customRoleName ?? policy.customRoleId { return "custom role \(role)" }
        return policy.permissions.joined(separator: ", ")
    }

    static func until(_ policy: Policy, date: (Date) -> String) -> String {
        guard let end = policy.until else { return "no end" }
        return policy.ended ? "ended \(date(end))" : date(end)
    }

    /// At most three, so that one long policy doesn't stretch the table.
    private static func few(_ list: String) -> String {
        let items = list.components(separatedBy: ", ")
        guard items.count > 3 else { return list }
        return items.prefix(2).joined(separator: ", ") + " and \(items.count - 2) more"
    }

    public static func table(_ policies: [Policy], date: (Date) -> String) -> TextTable {
        var table = TextTable(headers: ["name", "effect", "permissions", "who", "where", "until"])
        for policy in policies {
            table.addRow([
                policy.name, policy.effect.rawValue, few(permissions(policy)), few(who(policy)), few(places(policy)),
                until(policy, date: date),
            ])
        }
        return table
    }

    public static func detail(_ policy: Policy, date: (Date) -> String) -> TextTable {
        var table = TextTable(headers: ["field", "value"])
        table.addRow(["name", policy.name])
        table.addRow(["id", policy.id])
        if let description = policy.description, !description.isEmpty { table.addRow(["description", description]) }
        table.addRow([policy.effect.rawValue, permissions(policy)])
        table.addRow(["who", who(policy)])
        if !policy.except.isEmpty {
            table.addRow(["except", policy.except.map(reference).joined(separator: ", ")])
        }
        table.addRow(["where", places(policy)])
        if let unlabeled = policy.unlabeled { table.addRow(["unlabeled", unlabeled.rawValue]) }
        table.addRow(["until", until(policy, date: date)])
        if let condition = policy.when { table.addRow(["when", condition]) }
        if let since = policy.usageSince {
            table.addRow(["last used", policy.lastUsed ?? "not since \(date(since))"])
        }
        table.addRow(["managed by", policy.originRef ?? policy.origin.rawValue])
        table.addRow(["revision", "\(policy.revision)"])
        return table
    }

    /// One sentence after a save. A policy without an end says so.
    public static func saved(_ policy: Policy, _ verb: String, date: (Date) -> String) -> String {
        let end = policy.until.map { policy.ended ? "It ended \(date($0))." : "It ends \(date($0))." }
        return "Policy '\(policy.name)' \(verb). \(end ?? "It has no end.")"
    }

    /// What a policy would do, for `--dry-run`.
    public static func preview(_ preview: Preview, blocks: Bool) -> String {
        var lines: [String] = []
        let verb = blocks ? "Would block" : "Would allow"
        lines.append(
            "\(verb) \(count(preview.actions.count, "permission")): \(preview.actions.joined(separator: ", "))")
        if let people = preview.people, let machines = preview.machines {
            lines.append("For \(count(people, "person", "people")) and \(count(machines, "machine"))")
        } else {
            lines.append("For everyone")
        }
        if !preview.affected.isEmpty || preview.hiddenAffected > 0 {
            lines.append(blocks ? "It would take permissions from:" : "These take permissions from it:")
            for other in preview.affected {
                let maybe = other.conditional ? " (in some cases)" : ""
                lines.append("  \(other.name)\(maybe): \(other.actions.joined(separator: ", "))")
            }
            if preview.hiddenAffected > 0 { lines.append("  \(preview.hiddenAffected) that you can't see") }
        }
        lines.append("Nothing was saved.")
        return lines.joined(separator: "\n")
    }

    private static func count(_ number: Int, _ one: String, _ many: String? = nil) -> String {
        "\(number) \(number == 1 ? one : many ?? one + "s")"
    }
}
