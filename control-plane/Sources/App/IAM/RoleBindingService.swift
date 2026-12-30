import Fluent
import Foundation
import SQLKit
import Vapor

/// Gives a role to one principal on one node, for the services that make somebody
/// an admin of what they created, and takes away the names of what is deleted.
///
/// Each such role is a policy of its own (#2002), written here together with the
/// `role_bindings` row that holds its names.
enum RoleBindingService {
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
            let sql = try transaction.requireSQL()
            if let principal { try await keep(principal, on: transaction) }
            let rows = try await sql.raw(
                "SELECT id FROM \(ident: table) WHERE id = \(bind: node.id) FOR UPDATE"
            ).all()
            guard !rows.isEmpty else { throw Abort(.notFound, reason: "Grant target not found") }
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
            case .label: throw Abort(.badRequest, reason: "Only a policy can name a label")
            }
        guard kept else { throw Abort(.notFound, reason: "The principal of this grant no longer exists") }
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
        origin: AccessPolicyOrigin = .manual,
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
            origin: origin,
            expiresAt: expiresAt,
            on: db
        )
    }

    /// Idempotently grant the role with definition-row id `roleID` to a
    /// principal on a node. A policy that gives exactly this is refreshed (it
    /// ends at `expiresAt` from now on) rather than duplicated. One that gives
    /// it to others too is left as it is, unless it already ends then.
    ///
    /// Callers validate the id names a live, in-scope role *before* granting
    /// (`MemberRoleResolver`); the binding row itself
    /// stores it blind — a dangling id is dropped by every read path.
    ///
    /// The database doesn't refuse a second policy for the same role. Callers
    /// lock the principal or the node first when two of them can meet.
    static func grant(
        principalType: IAMPrincipalType,
        principalID: UUID,
        roleID: UUID,
        nodeType: IAMNodeType,
        nodeID: UUID,
        createdBy: UUID?,
        origin: AccessPolicyOrigin = .manual,
        originRef: String? = nil,
        expiresAt: Date? = nil,
        on db: Database
    ) async throws {
        let existing = try await RoleBinding.query(on: db)
            .filter(\.$principalType == principalType.rawValue)
            .filter(\.$principalID == principalID)
            .filter(\.$roleID == roleID)
            .filter(\.$nodeType == nodeType.rawValue)
            .filter(\.$nodeID == nodeID)
            .all()
        if existing.contains(where: { $0.expiresAt == expiresAt }) { return }

        // One transaction, because the policy and its row need each other. It
        // nests as a savepoint when the caller has one open.
        try await db.transaction { db in
            for binding in existing {
                if let policyID = binding.policyID {
                    guard let policy = try await AccessPolicy.find(policyID, on: db),
                        try await AccessPolicyStore.isOneRole(policy, on: db)
                    else { continue }
                    policy.endsAt = expiresAt
                    policy.revision += 1
                    try await policy.save(on: db)
                }
                binding.expiresAt = expiresAt
                try await binding.save(on: db)
                return
            }
            try await insert(
                principalType: principalType, principalID: principalID, roleID: roleID,
                nodeType: nodeType, nodeID: nodeID, createdBy: createdBy, origin: origin, originRef: originRef,
                expiresAt: expiresAt, on: db)
        }
    }

    /// Adds a policy that gives one role to one principal on one node, whatever
    /// else gives it.
    static func insert(
        principalType: IAMPrincipalType,
        principalID: UUID,
        roleID: UUID,
        nodeType: IAMNodeType,
        nodeID: UUID,
        createdBy: UUID?,
        origin: AccessPolicyOrigin,
        originRef: String? = nil,
        expiresAt: Date? = nil,
        on db: Database
    ) async throws {
        try await db.transaction { db in
            let policyID = try await AccessPolicyStore.insertRolePolicy(
                principal: IAMPrincipal(type: principalType, id: principalID), roleID: roleID,
                node: IAMNode(type: nodeType, id: nodeID), endsAt: expiresAt, origin: origin, originRef: originRef,
                createdBy: createdBy, on: db)
            try await RoleBinding(
                principalType: principalType,
                principalID: principalID,
                roleID: roleID,
                nodeType: nodeType,
                nodeID: nodeID,
                expiresAt: expiresAt,
                createdBy: createdBy,
                policyID: policyID
            ).save(on: db)
        }
    }

    /// Remove every binding held by a principal, on any node in any
    /// organization. Called when the principal itself ceases to exist (user or
    /// group deletion): a departing principal's bindings do not live only in
    /// its own org — cross-org bindings are supported by design (issue #485) —
    /// so the sweep keys on the principal alone. Blocks stop naming it too.
    static func revokeAll(principalType: IAMPrincipalType, principalID: UUID, on db: Database) async throws {
        try await RoleBinding.query(on: db)
            .filter(\.$principalType == principalType.rawValue)
            .filter(\.$principalID == principalID)
            .delete()
        try await deletePolicyEntries(kinds: [.who, .except], type: principalType.rawValue, ids: [principalID], on: db)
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
    ///
    /// Blocks keep naming the principal. Leaving the organization must not lift
    /// one, because the same person can be invited again.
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
        try await deletePolicyEntries(kinds: [.where], type: nodeType.rawValue, ids: [nodeID], on: db)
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
            try await deletePolicyEntries(kinds: [.where], type: nodeType.rawValue, ids: chunk, on: db)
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
            try await deletePolicyEntries(
                kinds: [.who, .except], type: principalType.rawValue, ids: chunk, on: db)
        }
    }

    private static func deletePolicyEntries(
        kinds: [AccessPolicyEntry.Kind], type: String, ids: some Collection<UUID> & Sendable, on db: any Database
    ) async throws {
        try await AccessPolicyEntry.query(on: db)
            .filter(\.$kind ~~ kinds)
            .filter(\.$entityType == type)
            .filter(\.$entityID ~~ Array(ids))
            .delete()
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

    /// Whether a row names a resource of the project, in the two columns that say
    /// what it names.
    static func resourceTargets(in projectID: UUID, typeColumn: String, idColumn: String) -> SQLQueryString {
        let targets = IAMNodeType.allCases.compactMap { type -> SQLQueryString? in
            switch type {
            case .dnsRecord:
                return """
                    (\(ident: typeColumn) = \(bind: type.rawValue) AND \(ident: idColumn) IN (
                        SELECT r.id FROM dns_records r JOIN dns_zones z ON z.id = r.zone_id
                        WHERE z.project_id = \(bind: projectID)))
                    """
            case .virtualMachine, .sandbox, .image, .network, .floatingIP, .loadBalancer, .bucket, .securityGroup,
                .dnsZone, .volume, .volumeSnapshot, .sandboxSnapshot, .vmSnapshot, .serviceAccount:
                guard let table = type.table else { return nil }
                return """
                    (\(ident: typeColumn) = \(bind: type.rawValue) AND \(ident: idColumn) IN (
                        SELECT id FROM \(ident: table) WHERE project_id = \(bind: projectID)))
                    """
            case .project, .organization, .organizationalUnit, .site, .agent, .user, .platform:
                return nil
            }
        }
        let predicate = targets.joined(separator: " OR ")
        return "(\(predicate))"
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
