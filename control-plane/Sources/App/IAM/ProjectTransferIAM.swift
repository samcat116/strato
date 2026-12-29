import Fluent
import Foundation
import SQLKit
import Vapor

/// Ownership is checked when writing Cedar, but compiled policies run globally.
/// Refuse a cross-org move until its IAM dependencies have been removed by an
/// administrator. A transfer must neither silently revoke grants nor carry them
/// across a boundary without the destination's grant checks.
enum ProjectTransferIAM {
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

        if try await RoleBinding.query(on: db).active()
            .filter(\.$nodeType == IAMNodeType.project.rawValue)
            .filter(\.$nodeID == id).first() != nil
        {
            throw conflict("active role bindings on the project")
        }
        if try await RoleBindingService.activeResourceBindings(in: id, on: db).first() != nil {
            throw conflict("active resource role bindings listed at /api/projects/\(id)/resource-bindings")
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
            throw conflict("the project or its resources from the policy '\(try block.joined(AccessPolicy.self).name)'")
        }
        // Include disabled rows. A future enable must not revive a source grant.
        if try await IAMPolicy.query(on: db)
            .filter(\.$ownerType == IAMRoleOwnerType.project.rawValue)
            .filter(\.$ownerID == id).first() != nil
        {
            throw conflict("project policies")
        }
        if try await IAMRoleDefinition.query(on: db)
            .filter(\.$ownerType == IAMRoleOwnerType.project.rawValue)
            .filter(\.$ownerID == id).first() != nil
        {
            throw conflict("project roles")
        }
        if try await Guardrail.query(on: db)
            .filter(\.$nodeType == IAMNodeType.project.rawValue)
            .filter(\.$nodeID == id).first() != nil
        {
            throw conflict("project guardrails")
        }

        // An inherited rule scoped to its organization will naturally stop
        // matching. Only concrete references to the moving subtree need review.
        let node = IAMNode(type: .project, id: id)
        let references = try await sourceReferences(organizationID: source, on: db)
        let resolved = try await IAMResourceTree.resolve(Array(references), on: db)
        if resolved.values.contains(where: { $0.chain.contains(node) }) {
            throw conflict("source organization policies, roles or guardrails referencing the project or its resources")
        }

        // What is left has ended and gives nothing. It belongs to the old
        // organization, which must not keep a policy about a place it no longer has.
        guard let sql = db as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "Project IAM writes require a SQL database")
        }
        try await sql.raw(
            "DELETE FROM role_bindings WHERE \(places(in: id, typeColumn: "node_type", idColumn: "node_id"))"
        ).run()
        try await sql.raw(
            "DELETE FROM policy_entries WHERE kind = 'where' AND \(places(in: id, typeColumn: "entity_type", idColumn: "entity_id"))"
        ).run()
    }

    /// Whether a row names the project itself or a resource in it.
    private static func places(in projectID: UUID, typeColumn: String, idColumn: String) -> SQLQueryString {
        let resources = RoleBindingService.resourceTargets(in: projectID, typeColumn: typeColumn, idColumn: idColumn)
        return """
            ((\(ident: typeColumn) = 'project' AND \(ident: idColumn) = \(bind: projectID)) OR \(resources))
            """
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
        guard let sql = db as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "Project IAM writes require a SQL database")
        }
        let lock: SQLQueryString = exclusive ? "FOR UPDATE" : "FOR SHARE"
        try await sql.raw("SELECT id FROM projects WHERE id = \(bind: id) \(lock)").run()
    }

    private static func sourceReferences(organizationID: UUID, on db: any Database) async throws -> Set<IAMNode> {
        let policies = try await PolicyStore.owned(by: .organization, ownerID: organizationID, on: db)
        let roles = try await RoleStore.owned(by: .organization, ownerID: organizationID, on: db)
        // Include folders the project may have left in an earlier same-org move.
        let guardrails = try await Guardrail.query(on: db)
            .filter(\.$authored == true)
            .filter(
                .sql(
                    embed: """
                        ((node_type = 'organization' AND node_id = \(bind: organizationID))
                        OR (node_type = 'organizational_unit' AND node_id IN (
                            SELECT id FROM organizational_units WHERE organization_id = \(bind: organizationID))))
                        """)
            )
            .all()
        var references = Set<IAMNode>()
        func collect(_ text: String, id: String) throws {
            do {
                references.formUnion(try CedarAuthoredPolicyInspector.referencedNodes(cedarText: text, policyID: id))
            } catch {
                throw Abort(
                    .conflict, reason: "Cannot verify the scope of \(id). Correct its Cedar before transferring.")
            }
        }
        for policy in policies {
            try collect(policy.cedarText, id: PolicyDescriptor.policyID(policy.requireID()))
        }
        for role in roles {
            try collect(role.cedarText, id: RoleDescriptor.policyID(role.requireID()))
        }
        for guardrail in guardrails {
            try collect(guardrail.cedarText ?? "", id: GuardrailRendering.policyID(guardrail.requireID()))
        }
        for policy in try await AccessPolicy.query(on: db)
            .filter(\.$organizationID == organizationID).filter(\.$condition != nil).all()
        {
            guard let condition = policy.condition else { continue }
            try collect(
                "permit (principal, action, resource) when {\n\(condition)\n};", id: "the policy '\(policy.name)'")
        }
        return references
    }
}
