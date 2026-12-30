import Foundation
import Vapor

/// What a policy should say, before it is checked and saved (#2002).
struct AccessPolicyDraft: Sendable {
    var name: String
    var description: String?
    let effect: AccessPolicyEffect
    var permissions: [String]
    var everyone: Bool
    var names: AccessPolicyStore.Names
    var condition: String?
    var endsAt: Date?
    /// The label keys to lock where the policy applies, or nil for the ones that it
    /// newly reads. Not part of what is saved.
    var lockLabelKeys: [String]?
    /// What the author saw sign in as the service accounts that this makes system
    /// admin (`ServiceAccountSignIn.id`). Saving refuses any other.
    var confirmedSignIns: Set<UUID> = []

    static let maximumPermissions = 256
    /// The pairs of who and where that one policy may have. Each is a row.
    static let maximumPairs = 1000

    /// Checks everything that needs no database, and puts the rest in its stored
    /// form.
    func validated(nameChanged: Bool) throws -> AccessPolicyDraft {
        var draft = self
        if nameChanged { try Self.requireName(name) }
        if isForInstallation || names.places.contains(.platform) {
            try requireSystemAdminShape()
            return draft
        }
        draft.permissions = try Self.permissions(permissions, effect: effect)
        draft.condition = condition?.trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.condition?.isEmpty == true { draft.condition = nil }

        guard effect == .block || !everyone else {
            throw Abort(.badRequest, reason: "Only a block can be for everyone. Name who gets access instead")
        }
        guard effect == .block || names.except.isEmpty else {
            throw Abort(.badRequest, reason: "Only a block can have exceptions. Leave them out of 'who' instead")
        }
        if everyone, !names.who.isEmpty {
            throw Abort(.badRequest, reason: "Send either 'everyone' or 'who', not both")
        }
        guard everyone || !names.who.isEmpty else {
            throw Abort(.badRequest, reason: "Say who the policy is for in 'who'")
        }
        guard !names.places.isEmpty else {
            throw Abort(.badRequest, reason: "Say where the policy applies in 'where'")
        }
        try draft.requireLabels()
        let rows =
            effect == .allow
            ? names.who.count * names.places.count
            : names.who.count + names.except.count + names.places.count
        guard rows <= Self.maximumPairs else {
            throw Abort(
                .badRequest,
                reason: "One policy can hold \(Self.maximumPairs) pairs of who and where. Name a group or a folder")
        }
        if let place = names.places.first(where: { $0.type == .user }) {
            throw Abort(.badRequest, reason: "A policy can't apply to a \(place.type.rawValue)")
        }
        return draft
    }

    /// Checks the labels it matches on (#2010), and puts them in one order.
    private mutating func requireLabels() throws {
        names.labels = names.labels.filter { names.who.contains($0.key) || names.except.contains($0.key) }
        for label in names.labels.values { try label.validate() }

        var ways = names.narrowing.places.filter { names.places.contains($0.key) }
        for (place, choices) in ways {
            for choice in choices { try choice.validate() }
            ways[place] = Set(choices.map(\.normalized))
        }
        names.narrowing.places = ways
        let count = ways.values.reduce(0) { $0 + $1.count }
        guard count <= Self.maximumPairs else {
            throw Abort(.badRequest, reason: "One policy can narrow places in at most \(Self.maximumPairs) ways")
        }
        switch (effect, ways.isEmpty, names.narrowing.unlabeled) {
        case (.block, false, nil):
            throw Abort(
                .badRequest,
                reason:
                    "Say in 'unlabeled' what happens to resources without the label: 'block' or 'allow'. Labels aren't inherited, so many can lack it"
            )
        case (.allow, _, .some):
            throw Abort(
                .badRequest,
                reason: "Only a block has 'unlabeled'. What lacks the label isn't covered by an allow")
        case (.block, true, .some):
            throw Abort(.badRequest, reason: "'unlabeled' is for a block that is narrowed by a label in 'where'")
        default: break
        }
    }

    /// Whether it gives or blocks nothing any more.
    var hasEnded: Bool { endsAt.map { $0 <= Date() } ?? false }

    /// Whether it makes somebody system admin, which no other policy can.
    var isForInstallation: Bool { permissions.contains(SystemAdmins.permission) }

    /// Such a policy names people and service accounts, says until when, and nothing
    /// else.
    private func requireSystemAdminShape() throws {
        let permission = SystemAdmins.permission
        guard effect == .allow, permissions == [permission], names.places == [.platform] else {
            throw Abort(
                .badRequest,
                reason:
                    "'\(permission)' is for the whole installation. It must be the only permission of an allow that applies to the installation and nowhere else"
            )
        }
        guard !everyone, names.except.isEmpty, condition == nil, names.narrowing == PolicyNarrowing() else {
            throw Abort(
                .badRequest, reason: "A policy with '\(permission)' can't have exceptions, a condition or labels")
        }
        guard !names.who.isEmpty else { throw Abort(.badRequest, reason: "Say who the policy is for in 'who'") }
        guard names.who.count <= Self.maximumPairs,
            names.who.allSatisfy({ SystemAdmins.principalTypes.contains($0.type) })
        else {
            throw Abort(
                .badRequest,
                reason:
                    "Only people and service accounts can be system admin, each by name. A group, a VM, a sandbox or another workload can't"
            )
        }
    }

    /// A name that also works as the name of a file.
    private static func requireName(_ name: String) throws {
        let letters = name.unicodeScalars
        guard (1...AccessPolicyStore.maximumNameLength).contains(letters.count),
            letters.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }),
            letters.first != "-", letters.last != "-"
        else {
            throw Abort(
                .badRequest,
                reason:
                    "A policy's name can have lowercase letters, digits and hyphens, at most \(AccessPolicyStore.maximumNameLength), and can't start or end with a hyphen"
            )
        }
        // The command line and the files take a name or an ID in the same spot.
        guard UUID(uuidString: name) == nil else {
            throw Abort(.badRequest, reason: "A policy's name can't look like an ID")
        }
    }

    /// The permissions without duplicates, in the order they came.
    private static func permissions(_ texts: [String], effect: AccessPolicyEffect) throws -> [String] {
        guard !texts.isEmpty else {
            throw Abort(.badRequest, reason: "List at least one permission")
        }
        guard texts.count <= maximumPermissions else {
            throw Abort(.badRequest, reason: "A policy can list at most \(maximumPermissions) permissions")
        }
        var seen = Set<String>()
        return try texts.filter { seen.insert($0).inserted }.map { text in
            if let problem = problem(with: PolicyPermission(text), effect: effect) {
                throw Abort(.badRequest, reason: problem)
            }
            return text
        }
    }

    /// Why a policy can't list this entry, or nil if it can.
    ///
    /// An entry that covers nothing is refused: it would read as access or as
    /// protection, and be neither.
    private static func problem(with entry: PolicyPermission, effect: AccessPolicyEffect) -> String? {
        switch entry {
        case .action(let action):
            if IAMRoleRegistry.platformActions.contains(action) { return IAMRoleRegistry.platformActionReason }
            if IAMRoleRegistry.identityActions.contains(action) {
                return "No policy decides '\(action)': people reach their own record, and system administrators any"
            }
            return IAMRoleRegistry.allActions.contains(action) ? nil : "Unknown permission '\(action)'"
        case .set(.admin, .some):
            return "'\(entry.text)' isn't a set. Use 'admin' for everything, or '\(entry.service ?? "vm"):editor'"
        case .set(_, .some(let service)):
            return entry.actions.isEmpty
                ? "'\(entry.text)' covers nothing: no permission in that set starts with '\(service):'" : nil
        case .set(_, nil):
            return nil
        case .service(let service):
            if effect == .allow {
                return "Only a block can use '\(entry.text)'. To allow, list permissions or use '\(service):editor'"
            }
            if service == IAMRoleRegistry.platformService { return IAMRoleRegistry.platformActionReason }
            return entry.actions.isEmpty ? "Unknown permission '\(entry.text)'" : nil
        case .everything:
            return effect == .allow ? "Only a block can use '*'. To allow everything, use 'admin'" : nil
        }
    }

    var entries: [PolicyPermission] { permissions.map(PolicyPermission.init) }

    /// The label keys that saving it locks at `place` unless its author decides
    /// otherwise: the ones of a resource there that it depends on, if whoever may
    /// change such a label could get around the policy.
    ///
    /// That goes for a block, which a label can take a resource out of. An admin
    /// below who lets something into an allow could allow the same there, except
    /// for what only a system administrator can allow. The labels in `who` are not
    /// among them: people carry those of their groups, which belong to the whole
    /// organization.
    func labelKeysToLock(at place: IAMNode) -> Set<String> {
        guard effect == .block || IAMRoleRegistry.systemAdminOnlyActions.contains(where: entries.covers) else {
            return []
        }
        let read = condition.flatMap { try? CedarConditionInspector.labelKeys(in: $0) } ?? []
        return names.narrowing.places[place, default: []].reduce(into: read) { $0.formUnion($1.keys) }
    }

    /// Whether saving it changes the compiled policy set.
    var isCompiled: Bool { condition != nil }
}

extension PolicyPermission {
    fileprivate var service: String? {
        if case .set(_, let service) = self { return service }
        return nil
    }
}

extension AccessPolicyDraft {
    /// A saved policy as a draft, for an edit to start from.
    init(_ policy: AccessPolicy, names: AccessPolicyStore.Names) {
        self.init(
            name: policy.name, description: policy.description, effect: policy.effect,
            permissions: policy.permissions, everyone: policy.everyone, names: names,
            condition: policy.condition, endsAt: policy.endsAt)
    }
}
