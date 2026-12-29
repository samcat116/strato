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

    /// Writes the rows that hold a policy's names and places, for a policy that has
    /// none yet.
    ///
    /// For an allow, that is a binding for each pair. A server from before
    /// policies reads those too: it gets the role when the policy is exactly one,
    /// and otherwise a row that it skips.
    static func insertNames(
        of policy: AccessPolicy, who: Set<IAMPrincipal>, except: Set<IAMPrincipal> = [], places: Set<IAMNode>,
        on db: any Database
    ) async throws {
        let id = try policy.requireID()
        guard policy.effect == .allow else {
            let entries =
                who.map { AccessPolicyEntry(policyID: id, principal: $0, kind: .who) }
                + except.map { AccessPolicyEntry(policyID: id, principal: $0, kind: .except) }
                + places.map { AccessPolicyEntry(policyID: id, place: $0) }
            try await entries.create(on: db)
            return
        }
        let role = policy.roleForOlderServers
        let bindings = who.flatMap { principal in
            places.map { place in
                let binding = RoleBinding(
                    principalType: principal.type, principalID: principal.id, roleID: role ?? RoleBinding.noRoleID,
                    nodeType: place.type, nodeID: place.id, expiresAt: policy.endsAt, createdBy: policy.createdBy,
                    policyID: id)
                if role == nil { binding.condition = "see the policy" }
                return binding
            }
        }
        try await bindings.create(on: db)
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
        return [slug(holder, limit: 24), slug(role, limit: 14), slug(place, limit: 18)]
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
    private static func insertWithFreeName(_ policy: AccessPolicy, on db: any Database) async throws {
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
                ON CONFLICT (organization_id, name) DO NOTHING RETURNING id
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
            let nodeType = IAMNodeType(rawValue: binding.nodeType),
            let policyID = try await AccessPolicyStore.insertRolePolicy(
                principal: IAMPrincipal(type: principalType, id: binding.principalID), roleID: binding.roleID,
                node: IAMNode(type: nodeType, id: binding.nodeID), endsAt: binding.expiresAt, origin: .manual,
                createdBy: binding.createdBy, on: db)
        else { return false }
        binding.policyID = policyID
        try await binding.save(on: db)
        return true
    }
}
