import Fluent
import Foundation
import SQLKit
import Vapor

/// The authoritative write and read path for grants. `role_bindings` is the
/// only policy representation changed by a grant mutation.
enum RoleBindingService {
    /// Insert the only active membership grant a principal may hold on one
    /// organization, folder, or project. The node row lock serializes grants
    /// of different roles, which the role-inclusive binding uniqueness key
    /// alone cannot do.
    static func insertExclusiveGrant(
        principalType: IAMPrincipalType,
        principalID: UUID,
        roleID: UUID,
        node: IAMNode,
        createdBy: UUID?,
        authorization: IAMRequestCache? = nil,
        on db: Database
    ) async throws {
        try await withMembershipNodeLocked(
            node, granting: roleID, to: (principalType, principalID), authorization: authorization, on: db
        ) { transaction in
            let existing = try await activeBindings(
                principalType: principalType, principalID: principalID,
                nodeType: node.type, nodeID: node.id, on: transaction)
            guard existing.isEmpty else {
                throw Abort(.conflict, reason: "Principal already has a role on this \(nodeLabel(node.type))")
            }
            try await grant(
                principalType: principalType, principalID: principalID, roleID: roleID,
                nodeType: node.type, nodeID: node.id, createdBy: createdBy, on: transaction)
        }
    }

    /// Replace all of a principal's bindings on a membership node with one
    /// canonical role binding.
    static func replaceExclusiveGrant(
        principalType: IAMPrincipalType,
        principalID: UUID,
        roleID: UUID,
        node: IAMNode,
        createdBy: UUID?,
        authorization: IAMRequestCache? = nil,
        on db: Database
    ) async throws {
        try await withMembershipNodeLocked(
            node, granting: roleID, to: (principalType, principalID), authorization: authorization, on: db
        ) { transaction in
            let existing = try await activeBindings(
                principalType: principalType, principalID: principalID,
                nodeType: node.type, nodeID: node.id, on: transaction)
            guard !existing.isEmpty else {
                throw Abort(.notFound, reason: "Principal has no role on this \(nodeLabel(node.type))")
            }
            try await revoke(
                principalType: principalType, principalID: principalID, roleID: nil,
                nodeType: node.type, nodeID: node.id, on: transaction)
            try await grant(
                principalType: principalType, principalID: principalID, roleID: roleID,
                nodeType: node.type, nodeID: node.id, createdBy: createdBy, on: transaction)
        }
    }

    /// Set a membership node to exactly one role, or to bare membership when
    /// `roleID` is nil. Unlike `replaceExclusiveGrant`, this accepts either a
    /// bound or bare current state and is used by organization membership.
    static func setExclusiveGrant(
        principalType: IAMPrincipalType,
        principalID: UUID,
        roleID: UUID?,
        node: IAMNode,
        createdBy: UUID?,
        authorization: IAMRequestCache? = nil,
        on db: Database
    ) async throws {
        try await withMembershipNodeLocked(
            node, granting: roleID, to: roleID == nil ? nil : (principalType, principalID),
            authorization: authorization, on: db
        ) { transaction in
            try await revoke(
                principalType: principalType, principalID: principalID, roleID: nil,
                nodeType: node.type, nodeID: node.id, on: transaction)
            if let roleID {
                try await grant(
                    principalType: principalType, principalID: principalID, roleID: roleID,
                    nodeType: node.type, nodeID: node.id, createdBy: createdBy, on: transaction)
            }
        }
    }

    /// Revoke every binding a principal holds directly on a membership node,
    /// returning the active roles removed for audit rendering.
    @discardableResult
    static func revokeExclusiveGrant(
        principalType: IAMPrincipalType,
        principalID: UUID,
        node: IAMNode,
        on db: Database
    ) async throws -> [UUID] {
        try await withMembershipNodeLocked(node, on: db) { transaction in
            let existing = try await activeBindings(
                principalType: principalType, principalID: principalID,
                nodeType: node.type, nodeID: node.id, on: transaction)
            guard !existing.isEmpty else {
                throw Abort(.notFound, reason: "Principal has no role on this \(nodeLabel(node.type))")
            }
            try await revoke(
                principalType: principalType, principalID: principalID, roleID: nil,
                nodeType: node.type, nodeID: node.id, on: transaction)
            return existing.map(\.roleID)
        }
    }

    /// Serialize a membership mutation on its organization, folder, or project
    /// row. Organization callers also use this boundary to make last-admin
    /// checks atomic with the membership and binding writes.
    ///
    /// A grant also names its role and principal, which then can't be deleted
    /// before the grant commits. Every caller that changes a user's membership
    /// has to name the user: deleting a user locks the user first and then the
    /// memberships, so the other order can end in a deadlock.
    static func withMembershipNodeLocked<T: Sendable>(
        _ node: IAMNode,
        granting roleID: UUID? = nil,
        to principal: (type: IAMPrincipalType, id: UUID)? = nil,
        authorization: IAMRequestCache? = nil,
        on db: Database,
        _ body: @Sendable @escaping (any Database) async throws -> T
    ) async throws -> T {
        let table: String
        switch node.type {
        case .organization: table = "organizations"
        case .organizationalUnit: table = "organizational_units"
        case .project: table = "projects"
        default:
            throw Abort(
                .internalServerError,
                reason: "Exclusive membership grants are unsupported on \(node.type.rawValue)")
        }
        return try await db.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else {
                throw Abort(.internalServerError, reason: "Membership grant writes require a SQL database")
            }
            if let principal { try await keep(principal, on: transaction) }
            let rows = try await sql.raw(
                "SELECT id FROM \(ident: table) WHERE id = \(bind: node.id) FOR UPDATE"
            ).all()
            guard !rows.isEmpty else { throw Abort(.notFound, reason: "Grant target not found") }
            if let authorization {
                try await ProjectTransferIAM.lockAuthorizedProject(node, cache: authorization, on: transaction)
            }
            if let roleID, try await !IAMRoleDefinition.keepRow(roleID, on: transaction) {
                throw Abort(.notFound, reason: "Role not found")
            }
            return try await body(transaction)
        }
    }

    /// Keeps the principal of a grant until the transaction ends. Bindings have
    /// no foreign key, so a delete at the same time would leave one behind.
    static func keep(_ principal: (type: IAMPrincipalType, id: UUID), on db: any Database) async throws {
        let kept =
            switch principal.type {
            case .user: try await User.keepRow(principal.id, on: db)
            case .group: try await Group.keepRow(principal.id, on: db)
            case .serviceAccount: try await ServiceAccount.keepRow(principal.id, on: db)
            case .workload: try await WorkloadRegistration.keepRow(principal.id, on: db)
            }
        guard kept else { throw Abort(.notFound, reason: "The principal of this grant no longer exists") }
    }

    private static func nodeLabel(_ type: IAMNodeType) -> String {
        type == .organizationalUnit ? "folder" : type.rawValue
    }

    /// Idempotently grant the seeded role `role` to a principal on a node —
    /// the form nearly every code path uses.
    static func grant(
        principalType: IAMPrincipalType,
        principalID: UUID,
        role: IAMRole,
        nodeType: IAMNodeType,
        nodeID: UUID,
        createdBy: UUID?,
        expiresAt: Date? = nil,
        on db: Database
    ) async throws {
        try await grant(
            principalType: principalType,
            principalID: principalID,
            roleID: role.seededID,
            nodeType: nodeType,
            nodeID: nodeID,
            createdBy: createdBy,
            expiresAt: expiresAt,
            on: db
        )
    }

    /// Idempotently grant the role with definition-row id `roleID` to a
    /// principal on a node. An existing row for the same (principal, role,
    /// node) is refreshed (its `expires_at` takes the new value) rather than
    /// duplicated.
    ///
    /// Callers validate the id names a live, in-scope role *before* granting
    /// (the member controllers' resolver, issue #608); the binding row itself
    /// stores it blind — a dangling id is dropped by every read path.
    static func grant(
        principalType: IAMPrincipalType,
        principalID: UUID,
        roleID: UUID,
        nodeType: IAMNodeType,
        nodeID: UUID,
        createdBy: UUID?,
        expiresAt: Date? = nil,
        on db: Database
    ) async throws {
        func find() async throws -> RoleBinding? {
            try await RoleBinding.query(on: db)
                .filter(\.$principalType == principalType.rawValue)
                .filter(\.$principalID == principalID)
                .filter(\.$roleID == roleID)
                .filter(\.$nodeType == nodeType.rawValue)
                .filter(\.$nodeID == nodeID)
                .first()
        }
        func refresh(_ existing: RoleBinding) async throws {
            if existing.expiresAt != expiresAt {
                existing.expiresAt = expiresAt
                try await existing.save(on: db)
            }
        }

        if let existing = try await find() {
            try await refresh(existing)
            return
        }
        let binding = RoleBinding(
            principalType: principalType,
            principalID: principalID,
            roleID: roleID,
            nodeType: nodeType,
            nodeID: nodeID,
            expiresAt: expiresAt,
            createdBy: createdBy
        )
        binding.createdAt = Date()
        // A concurrent writer may win the insert race on the uniqueness key.
        // Adopt the winner's row then, and apply our expiry.
        if try await !binding.insertUnlessPresent(on: db), let existing = try await find() {
            try await refresh(existing)
        }
    }

    /// Revoke a principal's binding(s) on a node — one seeded role, or all of
    /// the principal's roles there when `role` is nil (e.g. membership
    /// removal).
    static func revoke(
        principalType: IAMPrincipalType,
        principalID: UUID,
        role: IAMRole? = nil,
        nodeType: IAMNodeType,
        nodeID: UUID,
        on db: Database
    ) async throws {
        try await revoke(
            principalType: principalType,
            principalID: principalID,
            roleID: role?.seededID,
            nodeType: nodeType,
            nodeID: nodeID,
            on: db
        )
    }

    /// Revoke a principal's binding(s) on a node — one role by definition-row
    /// id, or all of the principal's roles there when `roleID` is nil.
    static func revoke(
        principalType: IAMPrincipalType,
        principalID: UUID,
        roleID: UUID?,
        nodeType: IAMNodeType,
        nodeID: UUID,
        on db: Database
    ) async throws {
        let query = RoleBinding.query(on: db)
            .filter(\.$principalType == principalType.rawValue)
            .filter(\.$principalID == principalID)
            .filter(\.$nodeType == nodeType.rawValue)
            .filter(\.$nodeID == nodeID)
        if let roleID {
            query.filter(\.$roleID == roleID)
        }
        try await query.delete()
    }

    /// Remove every binding held by a principal, on any node in any
    /// organization. Called when the principal itself ceases to exist (user or
    /// group deletion): a departing principal's bindings do not live only in
    /// its own org — cross-org bindings are supported by design (issue #485) —
    /// so the sweep keys on the principal alone.
    static func revokeAll(principalType: IAMPrincipalType, principalID: UUID, on db: Database) async throws {
        try await RoleBinding.query(on: db)
            .filter(\.$principalType == principalType.rawValue)
            .filter(\.$principalID == principalID)
            .delete()
    }

    /// Remove a principal's bindings on every node whose tree root is
    /// `organizationID` — the offboarding sweep for leaving one org. Bindings
    /// the principal holds in *other* orgs are deliberately untouched: those
    /// are the other orgs' grants to revoke, not this one's.
    ///
    /// Sweeping the whole subtree (not just the org node) matters: a removed
    /// member's project- and resource-level bindings inside the org would
    /// otherwise outlive the membership as cross-org access nobody gated
    /// through `iam:grantExternal` (issue #485). Bindings on nodes whose chain
    /// no longer resolves to any org are left alone — they cannot be
    /// attributed to this org, and a dangling node's bindings are dropped when
    /// the node deletion's own `revokeAll(nodeType:nodeID:)` runs.
    static func revokeAll(
        principalType: IAMPrincipalType,
        principalID: UUID,
        rootedInOrganization organizationID: UUID,
        on db: Database
    ) async throws {
        let bindings = try await RoleBinding.query(on: db)
            .filter(\.$principalType == principalType.rawValue)
            .filter(\.$principalID == principalID)
            .all()
        var rootByNode: [IAMNode: UUID?] = [:]
        for binding in bindings {
            guard let nodeType = IAMNodeType(rawValue: binding.nodeType) else { continue }
            let node = IAMNode(type: nodeType, id: binding.nodeID)
            let root: UUID?
            if let cached = rootByNode[node] {
                root = cached
            } else {
                let chain = try await IAMResourceTree.ancestors(of: node, on: db)
                root = chain.last?.type == .organization ? chain.last?.id : nil
                rootByNode[node] = root
            }
            if root == organizationID {
                try await binding.delete(on: db)
            }
        }
    }

    /// Remove every binding attached to a node. Called when the node itself is
    /// deleted (bindings have no FK to the resources they protect).
    static func revokeAll(nodeType: IAMNodeType, nodeID: UUID, on db: Database) async throws {
        try await RoleBinding.query(on: db)
            .filter(\.$nodeType == nodeType.rawValue)
            .filter(\.$nodeID == nodeID)
            .delete()
    }

    /// Remove every binding attached to any of `nodeIDs`, all of one type —
    /// the form a cascade delete needs, where removing one row takes a set of
    /// child nodes with it (a VM's checkpoints, a sandbox's snapshots, or
    /// every image and volume in an organization).
    static func revokeAll(nodeType: IAMNodeType, nodeIDs: [UUID], on db: Database) async throws {
        for chunk in chunked(nodeIDs) {
            try await RoleBinding.query(on: db)
                .filter(\.$nodeType == nodeType.rawValue)
                .filter(\.$nodeID ~~ chunk)
                .delete()
        }
    }

    /// Remove every binding held by any of `principalIDs`, all of one type —
    /// the principal-side counterpart, for a delete that takes a set of
    /// principals with it (a project's service accounts, an organization's
    /// groups and registered workloads).
    static func revokeAll(
        principalType: IAMPrincipalType, principalIDs: [UUID], on db: Database
    ) async throws {
        for chunk in chunked(principalIDs) {
            try await RoleBinding.query(on: db)
                .filter(\.$principalType == principalType.rawValue)
                .filter(\.$principalID ~~ chunk)
                .delete()
        }
    }

    /// `IN` lists are bounded: Postgres refuses a statement with more than
    /// 65535 bind parameters, and plans a long list poorly well before that.
    /// Container deletes hand these sweeps whole-organization id sets, so the
    /// chunking lives here rather than at each call site.
    private static let deleteChunkSize = 1000

    private static func chunked(_ ids: [UUID]) -> [ArraySlice<UUID>] {
        stride(from: 0, to: ids.count, by: deleteChunkSize).map {
            ids[$0..<min($0 + deleteChunkSize, ids.count)]
        }
    }

    /// Shared by transfer preflight and resource grant management. Match the
    /// binding target (never its principal) and exclude the project's own
    /// membership grants. DNS records belong to a project through their zone.
    static func activeResourceBindings(in projectID: UUID, on db: any Database) -> QueryBuilder<RoleBinding> {
        let targets = IAMNodeType.allCases.compactMap { type -> SQLQueryString? in
            switch type {
            case .dnsRecord:
                return """
                    (node_type = \(bind: type.rawValue) AND node_id IN (
                        SELECT r.id FROM dns_records r JOIN dns_zones z ON z.id = r.zone_id
                        WHERE z.project_id = \(bind: projectID)))
                    """
            case .virtualMachine, .sandbox, .image, .network, .floatingIP, .loadBalancer, .securityGroup, .dnsZone,
                .volume, .volumeSnapshot, .sandboxSnapshot, .vmSnapshot, .serviceAccount:
                guard let table = type.table else { return nil }
                return """
                    (node_type = \(bind: type.rawValue) AND node_id IN (
                        SELECT id FROM \(ident: table) WHERE project_id = \(bind: projectID)))
                    """
            case .project, .organization, .organizationalUnit, .site, .agent, .user, .platform:
                return nil
            }
        }
        let predicate = targets.joined(separator: " OR ")
        return RoleBinding.query(on: db).active().filter(.sql(embed: "(\(predicate))"))
    }

    /// The unexpired bindings on a node.
    static func activeBindings(nodeType: IAMNodeType, nodeID: UUID, on db: Database) async throws -> [RoleBinding] {
        try await RoleBinding.query(on: db)
            .filter(\.$nodeType == nodeType.rawValue)
            .filter(\.$nodeID == nodeID)
            .active()
            .all()
    }

    /// The unexpired bindings a principal holds on one node — the question the
    /// member surfaces ask ("does this user already have a role here?"),
    /// answered by the database rather than by loading a node's or a
    /// principal's whole binding set and filtering in Swift.
    static func activeBindings(
        principalType: IAMPrincipalType,
        principalID: UUID,
        nodeType: IAMNodeType,
        nodeID: UUID,
        on db: Database
    ) async throws -> [RoleBinding] {
        try await RoleBinding.query(on: db)
            .filter(\.$principalType == principalType.rawValue)
            .filter(\.$principalID == principalID)
            .filter(\.$nodeType == nodeType.rawValue)
            .filter(\.$nodeID == nodeID)
            .active()
            .all()
    }

    /// The unexpired bindings held by a principal.
    static func activeBindings(
        principalType: IAMPrincipalType, principalID: UUID, on db: Database
    ) async throws -> [RoleBinding] {
        try await RoleBinding.query(on: db)
            .filter(\.$principalType == principalType.rawValue)
            .filter(\.$principalID == principalID)
            .active()
            .all()
    }
}
