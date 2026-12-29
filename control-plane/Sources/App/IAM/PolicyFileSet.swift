import Crypto
import Fluent
import Foundation
import Vapor

/// A set of policy files, compared with the policies in the organization
/// (#2040).
///
/// A policy remembers the name of the set that made it. Only that set changes
/// it, and leaving its file out removes it. Policies made any other way are left
/// alone, except that a file that says exactly the same as one takes it over.
struct PolicyFileSet {
    let req: Request
    let organizationID: UUID
    let name: String

    static let maximumFiles = 500
    /// How many rows of who gains or loses what a plan lists.
    static let maximumAccessRows = 500

    // MARK: - What it says

    /// One file. Who and where are names or IDs, as `PolicyNameLookup` reads them.
    struct File: Content {
        let name: String
        let description: String?
        let effect: AccessPolicyEffect
        let permissions: [String]
        let everyone: Bool?
        let who: [String]?
        let except: [String]?
        let `where`: [Place]
        /// Whether a block that is narrowed by a label also blocks what lacks it.
        let unlabeled: AccessPolicyEffect?
        let until: Date?
        let when: String?

        /// A place, and the labels that narrow it. Just its name when none do. Each
        /// label is written like `team=payments`, or `team` for any value.
        struct Place: Content, Comparable {
            var place: String
            var labels: [String] = []
            /// The keys of which it must have the same value as the caller.
            var sameLabels: [String] = []

            private enum CodingKeys: String, CodingKey { case place, labels, sameLabels }

            init(_ place: String, _ narrowing: PlaceLabels = PlaceLabels()) {
                self.place = place
                labels = narrowing.labels.map(\.text)
                sameLabels = narrowing.same
            }

            init(from decoder: any Decoder) throws {
                if let name = try? decoder.singleValueContainer().decode(String.self) {
                    self.init(name)
                    return
                }
                let container = try decoder.container(keyedBy: CodingKeys.self)
                self.init(try container.decode(String.self, forKey: .place))
                labels = try container.decodeIfPresent([String].self, forKey: .labels) ?? []
                sameLabels = try container.decodeIfPresent([String].self, forKey: .sameLabels) ?? []
            }

            func encode(to encoder: any Encoder) throws {
                guard !labels.isEmpty || !sameLabels.isEmpty else {
                    var container = encoder.singleValueContainer()
                    return try container.encode(place)
                }
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(place, forKey: .place)
                if !labels.isEmpty { try container.encode(labels, forKey: .labels) }
                if !sameLabels.isEmpty { try container.encode(sameLabels, forKey: .sameLabels) }
            }

            static func < (a: Place, b: Place) -> Bool {
                (a.place, a.labels.joined(separator: "\n"), a.sameLabels.joined(separator: "\n"))
                    < (b.place, b.labels.joined(separator: "\n"), b.sameLabels.joined(separator: "\n"))
            }
        }
    }

    struct Plan: Content {
        /// The name of the set.
        let set: String
        /// Stands for these files and the policies they were compared with. An
        /// apply takes it, and stops when it would no longer be the same.
        let fingerprint: String
        let changes: [Change]
        /// How many policies already are as their file says.
        let unchanged: Int
        /// What the changes add up to, for each who and where.
        let access: [Access]
        /// How many more rows of `access` there are.
        let moreAccess: Int

        struct Change: Content {
            let name: String
            let kind: Kind
            /// Every field of a policy that is added or removed, and the fields that
            /// differ of one that changes. `locked labels` is no field: it has the label
            /// keys that this locks where the policy applies.
            let fields: [Field]

            enum Kind: String, Codable {
                case add
                case change
                /// It exists and says the same. From now on the file decides.
                case takeOver = "take_over"
                case remove
            }
        }

        struct Field: Content {
            let field: String
            let before: [String]
            let after: [String]
        }

        struct Access: Content {
            let effect: AccessPolicyEffect
            /// Nil for a block for everyone.
            let who: String?
            let `where`: String
            /// Actions that are newly allowed, or newly blocked.
            let added: [String]
            /// Actions that are no longer allowed, or no longer blocked.
            let removed: [String]
            /// It holds only under the condition of a policy.
            let conditional: Bool
        }
    }

    /// A plan and the writes that carry it out.
    private struct Prepared {
        let plan: Plan
        let writes: [AccessPolicyWriter.Change]
        /// The policies the set has now.
        let members: Set<UUID>
        /// The policies that the plan reads, also those that stay as they are.
        let read: [UUID: AccessPolicyWriter.Current]
    }

    private struct Step {
        let name: String
        let kind: Plan.Change.Kind
        let before: AccessPolicyDraft?
        let after: AccessPolicyDraft?
        /// The label keys that it locks, by place.
        var locks: [IAMNode: Set<String>] = [:]
    }

    // MARK: - Plan and apply

    func plan(_ files: [File]) async throws -> Plan { try await prepare(files).plan }

    /// - Parameter fingerprint: of the plan that somebody agreed to.
    func apply(_ files: [File], fingerprint: String) async throws -> Plan {
        let prepared = try await prepare(files)
        guard prepared.plan.fingerprint == fingerprint else { throw Self.outdated }
        guard !prepared.writes.isEmpty else { return prepared.plan }
        let (set, organizationID, members) = (name, organizationID, prepared.members)
        let names = prepared.read.mapValues(\.names)
        let revisions = prepared.read.mapValues(\.revision)
        try await writer.save(prepared.writes, in: organizationID, reason: "policy files applied: \(set)") { db in
            // The writer checks the revision of each policy that it changes. The plan
            // also speaks for the others: who gains and loses access depends on them.
            let found = try await AccessPolicy.query(on: db).filter(\.$id ~~ Array(revisions.keys)).all()
            guard try found.reduce(into: [:], { $0[try $1.requireID()] = $1.revision }) == revisions
            else { throw Self.outdated }
            // One can join or leave the set.
            let now = try await Self.members(of: set, in: organizationID, on: db)
            guard Set(now.compactMap(\.id)) == members else { throw Self.outdated }
            // Someone who leaves is taken out of a policy without a new revision.
            guard try await AccessPolicyStore.names(of: names.keys, on: db) == names else { throw Self.outdated }
        }
        return prepared.plan
    }

    static let outdated = Abort(
        .conflict, reason: "The policies or the files changed since this plan was made. Make a new plan")

    private var writer: AccessPolicyWriter { AccessPolicyWriter(req: req, set: name) }

    private static func members(
        of set: String, in organizationID: UUID, on db: any Database
    ) async throws -> [AccessPolicy] {
        try await AccessPolicy.query(on: db).filter(\.$organizationID == organizationID)
            .filter(\.$origin == .files).filter(\.$originRef == set).sort(\.$name).all()
    }

    private func prepare(_ files: [File]) async throws -> Prepared {
        guard !files.isEmpty else {
            throw Abort(
                .badRequest, reason: "There are no policy files. To remove a policy, leave out its file and keep others"
            )
        }
        if let twice = Dictionary(grouping: files, by: \.name).filter({ $0.value.count > 1 }).keys.min() {
            throw Abort(.badRequest, reason: "Two files have the policy '\(twice)'")
        }
        let drafts = try await drafts(files)
        let members = try await Self.members(of: name, in: organizationID, on: req.db)
        let named = try await AccessPolicy.query(on: req.db).filter(\.$organizationID == organizationID)
            .filter(\.$name ~~ files.map(\.name)).all()
        let current = try await current(members + named)
        try await requireControl(of: members.compactMap { current[$0.name] })
        if !members.isEmpty, Set(members.map(\.name)).isDisjoint(with: files.map(\.name)) {
            throw Abort(
                .conflict,
                reason: "None of the \(members.count) policies of the set '\(name)' is in these files. "
                    + "If they are someone else's, choose another name for this set")
        }

        var steps: [Step] = []
        var same: [AccessPolicyDraft] = []
        var writes: [AccessPolicyWriter.Change] = []
        var problems: [String] = []
        for draft in drafts {
            guard let existing = current[draft.name] else {
                let checked = try await blaming(draft.name) { try await check(draft) }
                steps.append(
                    Step(
                        name: draft.name, kind: .add, before: nil, after: checked.draft, locks: checked.labelLocks)
                )
                writes.append(.create(UUID(), checked))
                continue
            }
            let before = AccessPolicyDraft(existing.policy, names: existing.names)
            let isMember = existing.policy.origin == .files && existing.policy.originRef == name
            if !isMember, let problem = try await conflict(of: draft, with: existing) {
                problems.append(problem)
                continue
            }
            if isMember, before.saysTheSame(as: draft) {
                same.append(before)
                continue
            }
            let replaced = before.effect == draft.effect ? existing : nil
            let checked = try await blaming(draft.name) { try await check(draft, replacing: replaced) }
            steps.append(
                Step(
                    name: draft.name, kind: isMember ? .change : .takeOver, before: before, after: checked.draft,
                    locks: checked.labelLocks))
            if let replaced {
                writes.append(.update(replaced, checked))
            } else {
                // An allow that became a block is another policy of the same name.
                writes += [.delete(existing), .create(UUID(), checked)]
            }
        }
        guard problems.isEmpty else { throw Abort(.conflict, reason: problems.joined(separator: ". ")) }
        let kept = Set(files.map(\.name))
        for policy in members where !kept.contains(policy.name) {
            guard let existing = current[policy.name] else { continue }
            steps.append(
                Step(
                    name: policy.name, kind: .remove,
                    before: AccessPolicyDraft(existing.policy, names: existing.names), after: nil))
            writes.append(.delete(existing))
        }
        try await writer.requireAdministrator(after: writes, in: organizationID)
        return Prepared(
            plan: try await describe(
                steps, same: same,
                fingerprint: fingerprint(drafts, current: Array(current.values), locks: steps)),
            writes: writes, members: Set(members.compactMap(\.id)),
            read: current.values.reduce(into: [:]) { $0[$1.id] = $1 })
    }

    /// A place gives a policy its organization, and a file can name a place by an
    /// ID from another one.
    private func check(
        _ draft: AccessPolicyDraft, replacing current: AccessPolicyWriter.Current? = nil
    ) async throws -> AccessPolicyWriter.Checked {
        let checked = try await writer.check(draft, replacing: current)
        guard checked.organizationID == organizationID else {
            throw Abort(.badRequest, reason: "It names a place in another organization than the one of this set")
        }
        return checked
    }

    /// Adds the name of the file to what is wrong with it.
    private func blaming<Result>(_ name: String, _ body: () async throws -> Result) async throws -> Result {
        do {
            return try await body()
        } catch let error as any AbortError where error.status != .internalServerError {
            throw Abort(error.status, reason: "'\(name)': \(error.reason)")
        }
    }

    /// Whoever applies a set decides about all of it, so they must hold every
    /// place that it reaches.
    private func requireControl(of members: [AccessPolicyWriter.Current]) async throws {
        let places = members.reduce(into: Set<IAMNode>()) { $0.formUnion($1.names.places) }
        let held = try await req.ruleAdministration(of: places, write: true)
        let missing = members.count { !$0.names.places.isSubset(of: held) }
        guard missing == 0 else {
            throw Abort(
                .forbidden,
                reason: "The set '\(name)' has \(missing) \(missing == 1 ? "policy" : "policies") that you can't change"
            )
        }
    }

    /// Why a file can't have the name of a policy from elsewhere, or nil when it
    /// says the same and takes that one over.
    private func conflict(
        of draft: AccessPolicyDraft, with existing: AccessPolicyWriter.Current
    ) async throws -> String? {
        let taken = "'\(draft.name)': the organization already has a policy of that name"
        let readable = try await AccessPolicyController.readable([existing.names], known: [], req: req)
        guard !readable.isEmpty else { return taken }
        switch existing.policy.origin {
        case .files: return "\(taken), from the files '\(existing.policy.originRef ?? "")'"
        case .signIn: return "\(taken), which sign-in made"
        case .manual, .invitation: break
        }
        if existing.names.places.isSubset(of: readable),
            AccessPolicyDraft(existing.policy, names: existing.names).saysTheSame(as: draft)
        {
            return nil
        }
        return "\(taken), which wasn't made from files and says something else. Export it, or use another name"
    }

    // MARK: - Reading

    private func drafts(_ files: [File]) async throws -> [AccessPolicyDraft] {
        let found = try await PolicyNameLookup(req: req, organizationID: organizationID).find(
            who: files.flatMap { ($0.who ?? []) + ($0.except ?? []) }, places: files.flatMap { $0.where.map(\.place) })
        let who = try found.who.map { try $0.who }
        let principals = try await AccessPolicyController.principals(who.compactMap(\.name), on: req.db)
        var names = who[...]
        var places = try found.places.map { try IAMNode(resourceType: $0.type, resourceId: $0.id.uuidString) }[...]

        var drafts: [AccessPolicyDraft] = []
        for file in files {
            var own = AccessPolicyStore.Names()
            for (list, count) in [(\AccessPolicyStore.Names.who, file.who?.count), (\.except, file.except?.count)] {
                for name in names.prefix(count ?? 0) {
                    own.add(name, as: name.name.flatMap { principals[$0] }, in: organizationID, to: list)
                }
                names = names.dropFirst(count ?? 0)
            }
            try await blaming(file.name) {
                try own.setPlaces(
                    zip(places, file.where).map { node, place in
                        try (
                            node,
                            PlaceLabels(labels: place.labels.map(LabelTerm.init(text:)), same: place.sameLabels)
                        )
                    }, unlabeled: file.unlabeled)
            }
            places = places.dropFirst(file.where.count)
            let draft = AccessPolicyDraft(
                name: file.name, description: file.description?.trimmingCharacters(in: .whitespacesAndNewlines),
                effect: file.effect, permissions: file.permissions, everyone: file.everyone ?? false, names: own,
                condition: file.when, endsAt: file.until)
            drafts.append(
                try await blaming(file.name) { try draft.validated(nameChanged: true, permissionsChanged: true) })
        }
        return drafts
    }

    /// By name, which is unique in the organization.
    private func current(_ policies: [AccessPolicy]) async throws -> [String: AccessPolicyWriter.Current] {
        let names = try await AccessPolicyStore.names(of: Set(policies.compactMap(\.id)), on: req.db)
        return try policies.reduce(into: [:]) { current, policy in
            let id = try policy.requireID()
            current[policy.name] = .init(
                policy: policy, names: names[id] ?? .init(), id: id, revision: policy.revision)
        }
    }

    // MARK: - Describing

    private func fingerprint(
        _ drafts: [AccessPolicyDraft], current: [AccessPolicyWriter.Current], locks steps: [Step]
    ) -> String {
        let files = drafts.map { draft in
            [
                draft.name, draft.description ?? "", draft.effect.rawValue, "\(draft.everyone)",
                draft.condition ?? "", draft.endsAt.map { "\(Int($0.timeIntervalSince1970))" } ?? "",
            ] + draft.permissions.sorted() + [""] + Self.parts(of: draft.names)
        }
        // With the names, which change without a new revision when someone leaves.
        let policies = current.map { [$0.id.uuidString, "\($0.revision)"] + Self.parts(of: $0.names) }
        // A key that was unlocked since would be locked again.
        let locks = steps.flatMap { step in
            step.locks.map { place, keys in ["locks", step.name, "\(place.type.rawValue):\(place.id)"] + keys.sorted() }
        }
        var hash = SHA256()
        // JSON, so that no value can pass for two.
        for part in [[name, organizationID.uuidString]]
            + (files + policies + locks).sorted(by: { $0.lexicographicallyPrecedes($1) })
        {
            hash.update(data: (try? JSONEncoder().encode(part)) ?? Data())
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func parts(of names: AccessPolicyStore.Names) -> [String] {
        names.who.map(\.subject).sorted() + [""] + names.except.map(\.subject).sorted() + [""]
            + names.places.map { "\($0.type.rawValue):\($0.id)" }.sorted() + [names.narrowing.unlabeled?.rawValue ?? ""]
            + names.narrowing.places.flatMap { place, ways in ways.map { part(of: $0, at: place) } }.sorted()
    }

    /// Field by field, not the text for people, so that no two meanings count as one.
    private static func part(of labels: PlaceLabels, at place: IAMNode) -> String {
        struct Part: Encodable {
            let type: String
            let id: UUID
            let labels: PlaceLabels
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let part = Part(type: place.type.rawValue, id: place.id, labels: labels)
        return (try? encoder.encode(part)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private func describe(
        _ steps: [Step], same: [AccessPolicyDraft], fingerprint: String
    ) async throws -> Plan {
        let drafts = steps.flatMap { [$0.before, $0.after].compactMap { $0 } }
        let references = try await PolicyNameLookup(req: req, organizationID: organizationID).references(
            who: drafts.reduce(into: []) { $0.formUnion($1.names.who.union($1.names.except)) },
            places: drafts.reduce(into: []) { $0.formUnion($1.names.places) },
            labels: drafts.reduce(into: [:]) { $0.merge($1.names.labels) { first, _ in first } })
        let words = Words(who: references.who, places: references.places)
        let access = Self.access(of: steps, same: same, words)
        return Plan(
            set: name, fingerprint: fingerprint,
            changes: steps.sorted { $0.name < $1.name }.map { step in
                let (before, after) = (words.fields(of: step.before), words.fields(of: step.after))
                let locked = step.locks.values.reduce(into: Set<String>()) { $0.formUnion($1) }.sorted()
                return .init(
                    name: step.name, kind: step.kind,
                    fields: Words.order.compactMap { field in
                        let (old, new) = (before[field] ?? [], after[field] ?? [])
                        return old == new ? nil : .init(field: field, before: old, after: new)
                    } + (locked.isEmpty ? [] : [.init(field: "locked labels", before: [], after: locked)]))
            },
            unchanged: same.count, access: Array(access.prefix(Self.maximumAccessRows)),
            moreAccess: max(0, access.count - Self.maximumAccessRows))
    }

    private struct Words {
        let who: [IAMPrincipal: String]
        let places: [IAMNode: String]

        /// The fields of a file, in the order a file has them.
        static let order = [
            "description", "allow", "block", "who", "except", "where", "unlabeled", "until", "when",
        ]

        func fields(of draft: AccessPolicyDraft?) -> [String: [String]] {
            guard let draft else { return [:] }
            return [
                "description": draft.description.map { $0.isEmpty ? [] : [$0] } ?? [],
                draft.effect.rawValue: draft.permissions.sorted(),
                "who": draft.everyone ? ["everyone"] : draft.names.who.compactMap { who[$0] }.sorted(),
                "except": draft.names.except.compactMap { who[$0] }.sorted(),
                "where": draft.names.places.flatMap { place in
                    draft.names.ways(at: place).map { self.place(place, $0) }
                }.sorted(),
                "unlabeled": draft.names.narrowing.unlabeled.map { [$0.rawValue] } ?? [],
                "until": draft.endsAt.map { [$0.formatted(.iso8601)] } ?? [],
                "when": draft.condition.map { [$0] } ?? [],
            ]
        }

        /// `folder/Production [class=restricted]`
        func place(_ place: IAMNode, _ labels: PlaceLabels, unlabeled: Bool = false) -> String {
            let name = places[place] ?? ""
            return labels.isEmpty ? name : "\(name) [\(labels.text)\(unlabeled ? ", or unlabeled" : "")]"
        }
    }

    /// Who gains or loses what. Taken over the whole set, so moving a permission
    /// from one policy to another shows no change. What holds under a condition is
    /// apart from what always does, so a changed condition shows as one that goes
    /// and one that comes.
    private static func access(of steps: [Step], same: [AccessPolicyDraft], _ words: Words) -> [Plan.Access] {
        struct Key: Hashable {
            let effect: AccessPolicyEffect
            let principal: IAMPrincipal?
            let place: IAMNode
            let labels: PlaceLabels
            let condition: String?
            let unlabeled: Bool
        }
        struct Reach {
            var before: Set<String> = []
            var after: Set<String> = []
        }
        var reaches: [Key: Reach] = [:]
        func add(
            _ draft: AccessPolicyDraft?, _ sides: [WritableKeyPath<Reach, Set<String>>], new: Bool = true,
            onlyFor excepted: IAMPrincipal? = nil
        ) {
            guard let draft, draft.endsAt.map({ $0 > Date() }) ?? true else { return }
            let actions = IAMRoleRegistry.allActions.filter(draft.entries.covers)
            let principals: [IAMPrincipal?] =
                excepted.map { [$0] } ?? (draft.everyone ? [nil] : draft.names.who.map { $0 })
            for principal in principals {
                for place in draft.names.places {
                    for labels in draft.names.ways(at: place) {
                        let key = Key(
                            effect: draft.effect, principal: principal, place: place, labels: labels,
                            condition: draft.condition,
                            unlabeled: draft.names.narrowing.unlabeled == .block)
                        guard new || reaches[key] != nil else { continue }
                        for side in sides { reaches[key, default: Reach()][keyPath: side].formUnion(actions) }
                    }
                }
            }
        }
        for step in steps {
            add(step.before, [\.before])
            add(step.after, [\.after])
        }
        for step in steps where step.before?.effect == .block && step.after?.effect == .block {
            // Whom a block leaves out before or after, but not both times: it starts
            // or stops holding for them, whatever it does for the others.
            let (old, new) = (step.before?.names.except ?? [], step.after?.names.except ?? [])
            for principal in old.subtracting(new) { add(step.after, [\.after], onlyFor: principal) }
            for principal in new.subtracting(old) { add(step.before, [\.before], onlyFor: principal) }
        }
        // What stays gives the same as before, also where another policy changes.
        for draft in same { add(draft, [\.before, \.after], new: false) }
        return reaches.compactMap { key, reach -> Plan.Access? in
            guard reach.before != reach.after else { return nil }
            return Plan.Access(
                effect: key.effect, who: key.principal.flatMap { words.who[$0] },
                where: words.place(key.place, key.labels, unlabeled: key.unlabeled),
                added: reach.after.subtracting(reach.before).sorted(),
                removed: reach.before.subtracting(reach.after).sorted(), conditional: key.condition != nil)
        }
        .sorted {
            ($0.who ?? "", $0.where, $0.effect.rawValue, $0.conditional ? 1 : 0, $0.added.count)
                < ($1.who ?? "", $1.where, $1.effect.rawValue, $1.conditional ? 1 : 0, $1.added.count)
        }
    }
}

extension AccessPolicyDraft {
    /// Whether two drafts of one name are the same policy, whatever order they
    /// list things in. A file holds its end to the second.
    fileprivate func saysTheSame(as other: AccessPolicyDraft) -> Bool {
        effect == other.effect && (description ?? "") == (other.description ?? "")
            && Set(permissions) == Set(other.permissions) && customRoleID == other.customRoleID
            && everyone == other.everyone && names == other.names && condition == other.condition
            && endsAt.map { Int($0.timeIntervalSince1970) } == other.endsAt.map { Int($0.timeIntervalSince1970) }
    }
}
