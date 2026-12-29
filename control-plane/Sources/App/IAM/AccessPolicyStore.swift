import Fluent
import Foundation
import SQLKit
import Vapor

/// Writes policies and the rows that hold their names (#2002).
enum AccessPolicyStore {
    /// How long a policy's name can be.
    static let maximumNameLength = 63

    /// Adds the policy that a role on one node is: one principal, one place, and
    /// a built-in role's set or a custom role.
    ///
    /// Nil when the node is under no organization, where a policy has nobody to
    /// belong to.
    static func insertRolePolicy(
        principal: IAMPrincipal, roleID: UUID, node: IAMNode, endsAt: Date?, origin: AccessPolicyOrigin,
        originRef: String? = nil, createdBy: UUID?, on db: any Database
    ) async throws -> UUID? {
        guard let organizationID = try await CrossOrgBindingGate.rootOrganizationID(of: node, on: db) else {
            return nil
        }
        let role = IAMRole(seededID: roleID)
        let policy = AccessPolicy(
            organizationID: organizationID,
            name: try await roleName(roleID, principal: principal, node: node, on: db),
            effect: .allow,
            permissions: role.map { [$0.rawValue] } ?? [],
            customRoleID: role == nil ? roleID : nil,
            endsAt: endsAt, origin: origin, originRef: originRef, createdBy: createdBy)
        try await insertWithFreeName(policy, on: db)
        return try policy.requireID()
    }

    /// Who a policy names, and where.
    struct Names: Equatable, Sendable {
        var who: Set<IAMPrincipal> = []
        var except: Set<IAMPrincipal> = []
        var places: Set<IAMNode> = []
        /// What the labels among who and except say. A row holds only an ID that is
        /// made from it.
        var labels: [IAMPrincipal: LabelTerm] = [:]
        var narrowing = PolicyNarrowing()

        /// Names somebody, or everyone who carries a label.
        mutating func add(
            _ who: AccessPolicyController.Who, as principal: IAMPrincipal?, in organizationID: UUID,
            to list: WritableKeyPath<Names, Set<IAMPrincipal>>
        ) {
            switch who {
            case .name:
                if let principal { self[keyPath: list].insert(principal) }
            case .label(let label):
                let principal = label.principal(in: organizationID)
                labels[principal] = label
                self[keyPath: list].insert(principal)
            }
        }

        /// A place that is listed several times matches in any of these ways.
        mutating func setPlaces(_ places: [(IAMNode, PlaceLabels)], unlabeled: AccessPolicyEffect?) throws {
            self.places = Set(places.map(\.0))
            narrowing = PolicyNarrowing(unlabeled: unlabeled)
            for (place, labels) in places where !labels.isEmpty {
                narrowing.places[place, default: []].insert(labels.normalized)
            }
            if places.contains(where: { $1.isEmpty && narrowing.places[$0] != nil }) {
                throw Abort(
                    .badRequest,
                    reason: "A place is listed with labels and without. Without any, it already covers all of it")
            }
        }

        /// The ways to match at a place: one that asks for nothing when no label
        /// narrows it.
        func ways(at place: IAMNode) -> [PlaceLabels] {
            narrowing.places[place].map { $0.sorted { $0.text < $1.text } } ?? [PlaceLabels()]
        }

        /// The keys of every label it matches on.
        var labelKeys: Set<String> {
            narrowing.places.values.joined().reduce(into: Set(labels.values.map(\.key))) { $0.formUnion($1.keys) }
        }
    }

    /// Writes the rows that hold a policy's names and places, for a policy that has
    /// none yet.
    static func insertNames(of policy: AccessPolicy, _ names: Names, on db: any Database) async throws {
        guard policy.effect == .allow else { return try await entries(for: policy, names).create(on: db) }
        try await bindings(for: policy, names).create(on: db)
    }

    /// Keeps everyone and everything named from being deleted until the
    /// transaction ends. The rows of a policy have no foreign key to them, so a
    /// delete at the same time would leave them behind.
    ///
    /// People come first, as in `RoleBindingService.withMembershipNodeLocked`.
    static func keep(_ principals: Set<IAMPrincipal>, on db: any Database) async throws {
        for (type, members) in Dictionary(grouping: principals, by: \.type).sorted(by: {
            $0.key.rawValue < $1.key.rawValue
        }) {
            guard let table = type.table else { continue }
            try await keep(members.map(\.id), in: table, on: db)
        }
    }

    static func keep(_ places: Set<IAMNode>, on db: any Database) async throws {
        for (type, members) in Dictionary(grouping: places, by: \.type).sorted(by: { $0.key.rawValue < $1.key.rawValue }
        ) {
            guard let table = type.table else { continue }
            try await keep(members.map(\.id), in: table, on: db)
        }
    }

    private static func keep(_ ids: [UUID], in table: String, on db: any Database) async throws {
        guard let sql = db as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "Policy writes require a SQL database")
        }
        let kept = try await sql.raw(
            "SELECT id FROM \(ident: table) WHERE id = ANY(\(bind: ids)) ORDER BY id FOR KEY SHARE"
        ).all()
        guard kept.count == ids.count else {
            throw Abort(.conflict, reason: "Something that this policy names was just deleted. Load the names again")
        }
    }

    /// Who a row of an allow names, and where.
    private struct Pair: Hashable {
        let principalType: String
        let principalID: UUID
        let nodeType: String
        let nodeID: UUID
        init(_ row: RoleBinding) {
            (principalType, principalID) = (row.principalType, row.principalID)
            (nodeType, nodeID) = (row.nodeType, row.nodeID)
        }
    }

    /// Whether an allow gives everyone in it access at all of its places.
    ///
    /// A server from before policies revokes one row, so a policy of several
    /// people and places can lack a pair. Its names don't show that, and saving
    /// them would give the access back.
    static func isWhole(_ policy: AccessPolicy, _ names: Names, on db: any Database) async throws -> Bool {
        guard policy.effect == .allow else { return true }
        let rows = try await RoleBinding.query(on: db).filter(\.$policyID == policy.requireID()).all()
        return try Set(bindings(for: policy, names).map(Pair.init)).isSubset(of: rows.map(Pair.init))
    }

    /// Holds the rows that name who and where, without waiting for them.
    ///
    /// Call it with the policy's own row held. A deletion of a person, group or
    /// place takes these rows first and then the policy's, so waiting here could
    /// be a deadlock.
    ///
    /// - Returns: false when somebody else is changing them.
    static func holdNames(of id: UUID, on sql: any SQLDatabase) async throws -> Bool {
        do {
            for table in ["role_bindings", "policy_entries"] {
                try await sql.raw(
                    "SELECT id FROM \(ident: table) WHERE policy_id = \(bind: id) FOR UPDATE NOWAIT"
                ).run()
            }
            return true
        } catch  where DatabaseTransactionFailure.classify(error) == .lockNotAvailable {
            return false
        }
    }

    /// Makes a saved policy name exactly these.
    ///
    /// New rows go in before old ones come out, because a policy with no rows left
    /// is deleted by a trigger.
    static func replaceNames(of policy: AccessPolicy, with names: Names, on db: any Database) async throws {
        let id = try policy.requireID()
        guard policy.effect == .allow else {
            struct Key: Hashable {
                let kind: AccessPolicyEntry.Kind
                let type: String
                let id: UUID
                init(_ entry: AccessPolicyEntry) {
                    (kind, type, id) = (entry.kind, entry.entityType, entry.entityID)
                }
            }
            let old = try await AccessPolicyEntry.query(on: db).filter(\.$policyID == id).all()
            let wanted = try entries(for: policy, names)
            let kept = Set(old.map(Key.init)), wantedKeys = Set(wanted.map(Key.init))
            try await wanted.filter { !kept.contains(Key($0)) }.create(on: db)
            let gone = old.filter { !wantedKeys.contains(Key($0)) }.compactMap(\.id)
            if !gone.isEmpty { try await AccessPolicyEntry.query(on: db).filter(\.$id ~~ gone).delete() }
            return
        }
        let old = try await RoleBinding.query(on: db).filter(\.$policyID == id).all()
        let wanted = try bindings(for: policy, names)
        let kept = Set(old.map(Pair.init)), pairs = Set(wanted.map(Pair.init))
        try await wanted.filter { !kept.contains(Pair($0)) }.create(on: db)
        try await refreshRows(of: policy, on: db)
        let gone = old.filter { !pairs.contains(Pair($0)) }.compactMap(\.id)
        if !gone.isEmpty { try await RoleBinding.query(on: db).filter(\.$id ~~ gone).delete() }
    }

    /// Makes the rows of an allow say what a server from before policies needs to
    /// know about it now, without a change to who or where.
    static func refreshRows(of policy: AccessPolicy, on db: any Database) async throws {
        let role = policy.roleForOlderServers
        try await RoleBinding.query(on: db).filter(\.$policyID == policy.requireID())
            .set(\.$roleID, to: role ?? RoleBinding.noRoleID)
            .set(\.$condition, to: role == nil ? skippedByOlderServers : nil)
            .set(\.$expiresAt, to: policy.endsAt)
            .update()
    }

    private static let skippedByOlderServers = "see the policy"

    /// Who each policy names, and where. A kind of name or place that this build
    /// doesn't know is left out.
    static func names(of ids: some Collection<UUID>, on db: any Database) async throws -> [UUID: Names] {
        guard !ids.isEmpty else { return [:] }
        var names: [UUID: Names] = [:]
        for policy in try await AccessPolicy.query(on: db).filter(\.$id ~~ ids).filter(\.$labels != nil).all() {
            guard let id = policy.id, let labels = policy.labels, let organizationID = policy.organizationID else {
                continue
            }
            names[id, default: Names()].narrowing = labels.narrowing
            names[id, default: Names()].labels = Dictionary(
                labels.named.map { ($0.principal(in: organizationID), $0) }, uniquingKeysWith: { first, _ in first })
        }
        for row in try await RoleBinding.query(on: db).filter(\.$policyID ~~ ids).all() {
            guard let id = row.policyID, let principal = IAMPrincipalType(rawValue: row.principalType),
                let node = IAMNodeType(rawValue: row.nodeType)
            else { continue }
            names[id, default: Names()].who.insert(IAMPrincipal(type: principal, id: row.principalID))
            names[id, default: Names()].places.insert(IAMNode(type: node, id: row.nodeID))
        }
        for entry in try await AccessPolicyEntry.query(on: db).filter(\.$policyID ~~ ids).all() {
            if entry.kind == .where {
                guard let type = IAMNodeType(rawValue: entry.entityType) else { continue }
                names[entry.policyID, default: Names()].places.insert(IAMNode(type: type, id: entry.entityID))
            } else {
                guard let type = IAMPrincipalType(rawValue: entry.entityType) else { continue }
                let principal = IAMPrincipal(type: type, id: entry.entityID)
                if entry.kind == .who {
                    names[entry.policyID, default: Names()].who.insert(principal)
                } else {
                    names[entry.policyID, default: Names()].except.insert(principal)
                }
            }
        }
        for (id, own) in names where !own.narrowing.places.isEmpty {
            // A place that is gone took its row along.
            names[id]?.narrowing.places = own.narrowing.places.filter { own.places.contains($0.key) }
        }
        return names
    }

    /// The policies set at any of these places.
    static func ids(at places: Set<IAMNode>, on db: any Database) async throws -> [UUID] {
        guard !places.isEmpty else { return [] }
        let byType = Dictionary(grouping: places, by: \.type)
        let bindings = try await RoleBinding.query(on: db)
            .group(.or) { any in
                for (type, nodes) in byType {
                    any.group(.and) { $0.filter(\.$nodeType == type.rawValue).filter(\.$nodeID ~~ nodes.map(\.id)) }
                }
            }
            .all().compactMap(\.policyID)
        let entries = try await AccessPolicyEntry.query(on: db)
            .filter(\.$kind == .where)
            .group(.or) { any in
                for (type, nodes) in byType {
                    any.group(.and) { $0.filter(\.$entityType == type.rawValue).filter(\.$entityID ~~ nodes.map(\.id)) }
                }
            }
            .all().map(\.policyID)
        return Array(Set(bindings + entries))
    }

    /// The policies that reach a principal: those that name it, a group it is in or
    /// a label it carries, and blocks for everyone, without those that leave it out.
    static func ids(reaching principal: IAMPrincipal?, on db: any Database) async throws -> [UUID] {
        guard let principal else { return [] }
        let byType = Dictionary(grouping: try await GroupMembers.identities(of: principal, on: db), by: \.type)
        let bindings = try await RoleBinding.query(on: db)
            .group(.or) { any in
                for (type, members) in byType {
                    any.group(.and) {
                        $0.filter(\.$principalType == type.rawValue).filter(\.$principalID ~~ members.map(\.id))
                    }
                }
            }
            .all().compactMap(\.policyID)
        let entries = try await AccessPolicyEntry.query(on: db)
            .filter(\.$kind != .where)
            .group(.or) { any in
                for (type, members) in byType {
                    any.group(.and) {
                        $0.filter(\.$entityType == type.rawValue).filter(\.$entityID ~~ members.map(\.id))
                    }
                }
            }
            .all()
        let everyone = try await AccessPolicy.query(on: db).filter(\.$everyone == true).all().compactMap(\.id)
        return Array(
            Set(bindings + everyone + entries.filter { $0.kind == .who }.map(\.policyID))
                .subtracting(entries.filter { $0.kind == .except }.map(\.policyID)))
    }

    /// The rows of an allow: a binding for each pair of who and where.
    ///
    /// A server from before policies reads those too. It gets the role when the
    /// policy is exactly one, and otherwise a row that it skips.
    private static func bindings(for policy: AccessPolicy, _ names: Names) throws -> [RoleBinding] {
        let id = try policy.requireID()
        let role = policy.roleForOlderServers
        return names.who.flatMap { principal in
            names.places.map { place in
                let binding = RoleBinding(
                    principalType: principal.type, principalID: principal.id, roleID: role ?? RoleBinding.noRoleID,
                    nodeType: place.type, nodeID: place.id, expiresAt: policy.endsAt, createdBy: policy.createdBy,
                    policyID: id)
                if role == nil { binding.condition = skippedByOlderServers }
                return binding
            }
        }
    }

    private static func entries(for policy: AccessPolicy, _ names: Names) throws -> [AccessPolicyEntry] {
        let id = try policy.requireID()
        return names.who.map { AccessPolicyEntry(policyID: id, principal: $0, kind: .who) }
            + names.except.map { AccessPolicyEntry(policyID: id, principal: $0, kind: .except) }
            + names.places.map { AccessPolicyEntry(policyID: id, place: $0) }
    }

    /// Whether a policy is no more than one role for one principal in one place,
    /// so that an endpoint that knows only roles can show and change it.
    ///
    /// Such an endpoint must not change any other policy: it would alter access
    /// that its caller never saw.
    static func isOneRole(_ policy: AccessPolicy, on db: any Database) async throws -> Bool {
        guard policy.roleForOlderServers != nil, policy.origin != .files else { return false }
        return try await RoleBinding.query(on: db).filter(\.$policyID == policy.requireID()).count() == 1
    }

    /// The policies of these rows that say more than one role, by id.
    static func shared(among rows: [RoleBinding], on db: any Database) async throws -> [UUID: AccessPolicy] {
        let ids = Set(rows.compactMap(\.policyID))
        guard !ids.isEmpty else { return [:] }
        var shared: [UUID: AccessPolicy] = [:]
        for policy in try await AccessPolicy.query(on: db).filter(\.$id ~~ ids).all() {
            if try await !isOneRole(policy, on: db) { shared[try policy.requireID()] = policy }
        }
        return shared
    }

    // MARK: - Names

    /// `alice-editor-billing`, from what the role binding says.
    private static func roleName(
        _ roleID: UUID, principal: IAMPrincipal, node: IAMNode, on db: any Database
    ) async throws -> String {
        let role: String
        if let seeded = IAMRole(seededID: roleID) {
            role = seeded.rawValue
        } else {
            role = try await IAMRoleDefinition.find(roleID, on: db)?.name ?? "role"
        }
        let holder = try await IAMPrincipalNames.names(of: [principal], on: db)[principal] ?? principal.type.rawValue
        let place = try await IAMNodeNames.names(of: [node], on: db)[node] ?? node.type.rawValue
        return [slug(holder, limit: 22), slug(role, limit: 12), slug(place, limit: 18)]
            .filter { !$0.isEmpty }.joined(separator: "-")
    }

    /// Lowercase letters, digits and single hyphens.
    static func slug(_ text: String, limit: Int) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        let words = folded.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        return String(words.joined(separator: "-").prefix(limit)).trimmingCharacters(in: ["-"])
    }

    /// Inserts a policy whose name nobody chose, with a number after it if it is
    /// taken. `ON CONFLICT` keeps a taken name from aborting the transaction.
    static func insertWithFreeName(_ policy: AccessPolicy, on db: any Database) async throws {
        guard let sql = db as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "Policy writes require a SQL database")
        }
        let base = policy.name.isEmpty ? "policy" : policy.name
        for attempt in 1... {
            // A handful of people can share a name. Past that, stop counting.
            let suffix =
                switch attempt {
                case 1: ""
                case 2...9: "-\(attempt)"
                default: "-" + String(try policy.requireID().uuidString.lowercased().prefix(8))
                }
            policy.name = base + suffix
            let now = Date()
            let inserted = try await sql.raw(
                """
                INSERT INTO policies
                    (id, organization_id, name, effect, permissions, custom_role_id, ends_at, origin, origin_ref,
                     created_by, created_at, updated_at)
                VALUES (\(bind: policy.requireID()), \(bind: policy.organizationID), \(bind: policy.name),
                    \(bind: policy.effect.rawValue), \(bind: policy.permissions), \(bind: policy.customRoleID),
                    \(bind: policy.endsAt), \(bind: policy.origin.rawValue), \(bind: policy.originRef),
                    \(bind: policy.createdBy), \(bind: now), \(bind: now))
                ON CONFLICT DO NOTHING RETURNING id
                """
            ).all()
            if !inserted.isEmpty { return }
            guard attempt < 11 else { break }
        }
        throw Abort(.conflict, reason: "Could not find a free name for the policy '\(base)'")
    }
}

/// Gives every role binding that has no policy one of its own.
///
/// Runs at startup, so that access from before policies becomes policies, and
/// again from the maintenance loop, for rows a server from before the upgrade
/// writes while both run. The policy gives exactly the role the row gave, until
/// the same time, so nobody's access changes.
enum PolicyLinker {
    @discardableResult
    static func linkBindings(on db: any Database, logger: Logger) async throws -> Int {
        var linked = 0
        for binding in try await RoleBinding.query(on: db).filter(\.$policyID == nil).all() {
            let id = try binding.requireID()
            do {
                // One at a time: a row that can't be linked must not hold back the rest.
                if try await db.transaction({ try await link(id, on: $0) }) { linked += 1 }
            } catch {
                logger.error(
                    "Could not turn a role binding into a policy; it keeps giving its role",
                    metadata: ["binding_id": .string(id.uuidString), "error": .string(String(reflecting: error))])
            }
        }
        if linked > 0 {
            logger.info("Turned role bindings into policies", metadata: ["count": .stringConvertible(linked)])
        }
        return linked
    }

    /// Links one row, unless another server just did.
    private static func link(_ bindingID: UUID, on db: any Database) async throws -> Bool {
        guard let sql = db as? any SQLDatabase else { return false }
        let locked = try await sql.raw(
            """
            SELECT id FROM role_bindings WHERE id = \(bind: bindingID) AND policy_id IS NULL
            FOR UPDATE SKIP LOCKED
            """
        ).all()
        guard !locked.isEmpty, let binding = try await RoleBinding.find(bindingID, on: db),
            let principalType = IAMPrincipalType(rawValue: binding.principalType),
            let nodeType = IAMNodeType(rawValue: binding.nodeType)
        else { return false }
        let provider = try await SignInPolicies.provider(of: binding, on: db)
        guard
            let policyID = try await AccessPolicyStore.insertRolePolicy(
                principal: IAMPrincipal(type: principalType, id: binding.principalID), roleID: binding.roleID,
                node: IAMNode(type: nodeType, id: binding.nodeID), endsAt: binding.expiresAt,
                origin: provider == nil ? .manual : .signIn, originRef: provider?.uuidString,
                createdBy: binding.createdBy, on: db)
        else { return false }
        binding.policyID = policyID
        try await binding.save(on: db)
        return true
    }
}
