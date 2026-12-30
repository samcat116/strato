import Fluent
import Foundation
import SQLKit
import Vapor

/// Refuse a cross-org move until its IAM dependencies have been removed by an
/// administrator. A transfer must neither silently revoke grants nor carry them
/// across a boundary without the destination's grant checks.
enum ProjectTransferIAM {
    /// Ancestry used for the authorization decisions. A transfer changes the
    /// entire project subtree's inherited grants and ceilings, so a grant on
    /// the project alone is not permission to leave its folders.
    struct MoveAuthorization: Sendable {
        let source: [IAMNode]
        let destination: [IAMNode]
    }

    static func authorizeMove(
        project: IAMNode, destination: IAMNode, destinationOrganization: UUID, on req: Request
    ) async throws -> MoveAuthorization {
        // The project permission was already decided by the caller. Use the
        // same request-cached ancestry rather than authorizing a new location.
        let source = try await IAMResourceTree.resolve(project, cache: req.iamCache, on: req.db)
        let target = try await IAMResourceTree.resolve(destination, cache: req.iamCache, on: req.db)
        guard source.leafResolved, source.chain.first == project, source.chain.last?.type == .organization,
            target.leafResolved, target.chain.first == destination,
            target.chain.last == IAMNode(type: .organization, id: destinationOrganization)
        else { throw changedMoveHierarchy }

        let retainedAncestors = Set(target.chain)
        let leaving = source.chain.filter { $0.type == .organizationalUnit && !retainedAncestors.contains($0) }
        if !leaving.isEmpty {
            let permitted = try await req.canFilter("project:transfer", on: leaving)
            guard permitted.count == leaving.count else {
                throw Abort(.forbidden, reason: "Requires 'project:transfer' on every folder the project leaves")
            }
        }
        return MoveAuthorization(source: source.chain, destination: target.chain)
    }

    /// After the project row and quota locks are held, pin both folder trees
    /// against folder moves and compare the live chains with those authorized.
    /// A folder move may already hold its tree lock while waiting to rewrite the
    /// project's path. Never wait for that lock while holding the project row:
    /// retry instead. The shared lock is held through the transfer commit.
    static func lockAuthorizedMove(_ authorization: MoveAuthorization, on db: any Database) async throws {
        guard let project = authorization.source.first,
            let target = authorization.destination.first,
            let sourceOrg = authorization.source.last,
            let targetOrg = authorization.destination.last
        else { throw changedMoveHierarchy }
        let keys = Set([sourceOrg.id, targetOrg.id])
            .map { AdvisoryLockKey.object(.folderTree, id: $0) }.sorted()
        for key in keys {
            guard try await AdvisoryLock.tryAcquireSharedTransactionLock(key, on: db) else {
                throw changedMoveHierarchy
            }
        }
        let live = try await IAMResourceTree.resolve([project, target], on: db)
        guard live[project]?.chain == authorization.source, live[target]?.chain == authorization.destination
        else { throw changedMoveHierarchy }
    }

    private static var changedMoveHierarchy: Abort {
        Abort(.conflict, reason: "The project or destination hierarchy changed or is being moved. Reload and retry.")
    }

    static func requireSafeMove(
        _ project: Project, to organizationID: UUID, on db: any Database
    ) async throws {
        let id = try project.requireID()
        // Membership writers lock the same row. Recheck the source after
        // waiting so a stale same-org move cannot undo a concurrent transfer.
        try await lockProject(id, exclusive: true, on: db)
        guard let current = try await Project.find(id, on: db),
            current.$organization.id == project.$organization.id,
            current.$organizationalUnit.id == project.$organizationalUnit.id,
            let source = try await current.getRootOrganizationId(on: db)
        else { throw changedParent }
        guard source != organizationID else { return }

        let binding = try await RoleBinding.query(on: db).active()
            .filter(.sql(embed: "\(places(in: id, typeColumn: "node_type", idColumn: "node_id"))")).first()
        if let binding {
            guard let policy = try await AccessPolicy.find(binding.policyID, on: db) else {
                throw conflict("the access that \(binding.principalType) \(binding.principalID) has to it")
            }
            throw namedBy(policy.name)
        }
        let namedPlaces = AccessPolicyEntry.query(on: db)
            .join(AccessPolicy.self, on: \AccessPolicyEntry.$policyID == \AccessPolicy.$id)
            .filter(\.$kind == .where)
            .group(.or) { active in
                active.filter(AccessPolicy.self, \.$endsAt == nil)
                active.filter(AccessPolicy.self, \.$endsAt > Date())
            }
            .filter(.sql(embed: "\(places(in: id, typeColumn: "entity_type", idColumn: "entity_id"))"))
        if let block = try await namedPlaces.first() {
            throw namedBy(try block.joined(AccessPolicy.self).name)
        }
        // A policy set above the project stops applying to it by itself. Only a
        // condition that names something in it needs a look.
        let node = IAMNode(type: .project, id: id)
        let references = try await references(inConditionsOf: source, on: db)
        let resolved = try await IAMResourceTree.resolve(Array(references.keys), on: db)
        if let inside = resolved.first(where: { $0.value.chain.contains(node) }), let policy = references[inside.key] {
            throw namedBy(policy, where: "the condition of the policy")
        }

        // What is left has ended and gives nothing. It belongs to the old
        // organization, which must not keep a policy about a place it no longer has.
        let sql = try db.requireSQL()
        try await sql.raw(
            "DELETE FROM role_bindings WHERE \(places(in: id, typeColumn: "node_type", idColumn: "node_id"))"
        ).run()
        try await sql.raw(
            "DELETE FROM policy_entries WHERE kind = 'where' AND \(places(in: id, typeColumn: "entity_type", idColumn: "entity_id"))"
        ).run()
        // A machine can only be in groups of its own organization.
        try await sql.raw(
            """
            DELETE FROM group_machines
            WHERE service_account_id IN (SELECT id FROM service_accounts WHERE project_id = \(bind: id))
                OR registration_id IN (
                    SELECT id FROM workload_registrations
                    WHERE vm_id IN (SELECT id FROM vms WHERE project_id = \(bind: id))
                        OR sandbox_id IN (SELECT id FROM sandboxes WHERE project_id = \(bind: id)))
            """
        ).run()
    }

    /// Whether a row names the project itself or a resource in it.
    private static func places(in projectID: UUID, typeColumn: String, idColumn: String) -> SQLQueryString {
        let resources = RoleBindingService.resourceTargets(in: projectID, typeColumn: typeColumn, idColumn: idColumn)
        return """
            ((\(ident: typeColumn) = 'project' AND \(ident: idColumn) = \(bind: projectID)) OR \(resources))
            """
    }

    private static func namedBy(_ policy: String, where part: String = "the policy") -> Abort {
        conflict("the project and its resources from \(part) '\(policy)'")
    }

    private static func conflict(_ reason: String) -> Abort {
        Abort(.conflict, reason: "Before transferring this project to another organization, remove \(reason).")
    }

    private static var changedParent: Abort {
        Abort(.conflict, reason: "The project parent changed. Reload the project and retry.")
    }

    /// Project-level writes have already authorized against this request's
    /// cached ancestry. A write authorized in the old org must not land in the new one.
    static func lockAuthorizedProject(_ node: IAMNode, cache: IAMRequestCache, on db: any Database) async throws {
        guard node.type == .project else { return }
        guard let chain = cache.chain(of: node)?.chain else { throw changedParent }
        try await lockForWrite(chain: chain, on: db)
    }

    /// Hold the project in its checked location through a policy write.
    /// If a transfer won the lock, discard the stale authorization instead.
    static func lockForWrite(chain: [IAMNode], on db: any Database) async throws {
        let placement = chain.drop(while: { $0.type != .project })
        guard let project = placement.first else { return }
        try await lockProject(project.id, exclusive: false, on: db)
        guard try await IAMResourceTree.ancestors(of: project, on: db) == Array(placement)
        else { throw changedParent }
    }

    private static func lockProject(_ id: UUID, exclusive: Bool, on db: any Database) async throws {
        let sql = try db.requireSQL()
        let lock: SQLQueryString = exclusive ? "FOR UPDATE" : "FOR SHARE"
        try await sql.raw("SELECT id FROM projects WHERE id = \(bind: id) \(lock)").run()
    }

    /// The resources that conditions of the organization's policies name, each with
    /// a policy that does.
    private static func references(
        inConditionsOf organizationID: UUID, on db: any Database
    ) async throws -> [IAMNode: String] {
        var references: [IAMNode: String] = [:]
        for policy in try await AccessPolicy.query(on: db)
            .filter(\.$organizationID == organizationID).filter(\.$condition != nil).all()
        {
            guard let condition = policy.condition else { continue }
            do {
                for node in try CedarConditionInspector.referencedNodes(in: condition) {
                    references[node] = policy.name
                }
            } catch {
                throw Abort(
                    .conflict,
                    reason:
                        "The condition of the policy '\(policy.name)' can't be read. Correct it before transferring.")
            }
        }
        return references
    }
}
