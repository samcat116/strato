import Fluent
import Foundation
import Vapor

/// Reads and writes authored Cedar policies (issue #606).
///
/// Preparation validates entity UUIDs and rejects unconditional forbids
/// that could prevent policy administration. It also checks the following.
///
///   - its **effect** (`permit`/`forbid`) is read off the parsed text and
///     stored;
///   - its **resource scope** is contained inside the owner's subtree — an
///     org/project admin can only reach resources they already administer, and
///     this applies equally to forbids; and
///   - Cedar **accepts** it, compiled at write time against the schema the set
///     would have, so a policy that only fails at boot (`CedarPolicySetCache`
///     dropping the row) is caught here instead.
///
/// Authored-policy writes are policy-set writes: callers run them inside
/// `PolicySetVersionService.withPolicySetChange` and bump the version in the
/// same transaction — see `PolicyController`.
enum PolicyStore {

    // MARK: - Preparing a write

    /// The Cedar text and derived effect a write will store.
    struct Prepared: Equatable, Sendable {
        let cedarText: String
        let effect: IAMPolicyEffect
        /// Whether the policy's principal scope is constrained at all (false =
        /// the unconstrained `principal`, which a `permit` grants to everyone).
        let principalConstrained: Bool
        /// The single principal a `permit` grants to, when named by `==`/`in`;
        /// nil for unconstrained / bare-type / non-resolvable principal scopes.
        let principalScope: AuthoredResourceScope?
        /// Recheck placement inside the write transaction after preparation.
        let resourceChain: [IAMNode]
    }

    /// Turn authored text into the row's stored fields, proving containment and
    /// that Cedar accepts it.
    ///
    /// `owner` is the org or project the policy will belong to; the resource
    /// scope must sit inside its subtree. The candidate is compiled against the
    /// schema built from the live role rows — the same schema the compiled set
    /// uses — so a policy referencing an attribute the schema does not declare
    /// is rejected here rather than silently dropped at boot.
    static func prepare(
        id: UUID,
        cedarText: String,
        ownerType: IAMRoleOwnerType,
        ownerID: UUID,
        engine: any CedarEngine,
        on db: any Database
    ) async throws -> Prepared {
        guard !cedarText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PolicyError.emptyCedarText
        }
        let policyID = PolicyDescriptor.policyID(id)
        let shape = try CedarAuthoredPolicyInspector.describe(cedarText: cedarText, policyID: policyID, forWrite: true)

        // An owner's subtree never holds the platform, so listing a platform
        // action beside a live one would compile and do nothing.
        if case .explicit(let actions) = shape.actionScope,
            !actions.isDisjoint(with: IAMRoleRegistry.platformActions)
        {
            throw PolicyError.platformAction
        }
        let chain = try await requireContained(shape, ownerType: ownerType, ownerID: ownerID, on: db)
        if shape.unconditionallyForbidsPolicyAdministration {
            throw PolicyError.locksOutPolicyAdministration
        }
        try await compileCandidate(policyID: policyID, cedarText: cedarText, engine: engine, on: db)

        return Prepared(
            cedarText: cedarText, effect: shape.effect,
            principalConstrained: shape.principalConstrained, principalScope: shape.principalScope,
            resourceChain: chain)
    }

    /// Prove the policy's resource scope names something inside the owner's
    /// subtree.
    ///
    /// The scope has to name a concrete resource (`resource == X` /
    /// `resource in X`), because an unconfined `resource` reaches every
    /// resource of a type across every org — exactly what an org/project admin
    /// must not be able to author. Walking the named resource's ancestry and
    /// requiring the owner node on the chain is the same containment the tree
    /// already expresses for bindings and ceilings.
    ///
    /// Enabled policies are evaluated globally. Cross-organization transfers
    /// must therefore preserve containment, even for currently disabled rows.
    private static func requireContained(
        _ shape: AuthoredPolicyShape,
        ownerType: IAMRoleOwnerType,
        ownerID: UUID,
        on db: any Database
    ) async throws -> [IAMNode] {
        guard let ownerNodeType = ownerType.nodeType else {
            throw PolicyError.uncreatableOwnerType(ownerType.rawValue)
        }
        let ownerNode = IAMNode(type: ownerNodeType, id: ownerID)

        guard let scope = shape.resourceScope else {
            throw PolicyError.unscopedResource
        }
        guard let resourceNodeType = scope.type.nodeType else {
            throw PolicyError.principalResourceScope(scope.type.rawValue)
        }

        let resourceNode = IAMNode(type: resourceNodeType, id: scope.id)
        let chain = try await IAMResourceTree.ancestors(of: resourceNode, on: db)
        guard chain.contains(ownerNode) else {
            throw PolicyError.outOfScope(
                owner: "\(ownerType.rawValue)/\(ownerID)",
                resource: "\(scope.type.rawValue)/\(scope.id)")
        }
        return chain
    }

    /// Compile the candidate against the schema the store would have, the same
    /// per-policy validation `CedarPolicySetCache` runs at boot.
    private static func compileCandidate(
        policyID: String,
        cedarText: String,
        engine: any CedarEngine,
        on db: any Database
    ) async throws {
        let roles = try await RoleStore.allDescriptors(on: db)
        let schemaText = CedarSchemaBuilder.schemaText(roles: roles)
        let source = CedarPolicySource(id: policyID, text: cedarText)
        if let issue = engine.policyIssue(schemaText: schemaText, policy: source) {
            throw PolicyError.rejectedByCedar(issue)
        }
    }

    // MARK: - Queries

    /// The policies a node owns.
    static func owned(
        by ownerType: IAMRoleOwnerType, ownerID: UUID, on db: any Database
    ) async throws -> [IAMPolicy] {
        try await IAMPolicy.query(on: db)
            .filter(\.$ownerType == ownerType.rawValue)
            .filter(\.$ownerID == ownerID)
            .sort(\.$name)
            .all()
    }

    /// Every enabled authored policy owned by an organization or project on
    /// `chain` — the policies that could be in force at a node beneath them.
    ///
    /// Ownership scopes a policy the way it scopes a role: a project's policy
    /// is in force on the project and below, and nowhere else. Whether it
    /// actually reaches a given resource is a further containment question the
    /// caller answers per policy (see `WhoCanService`).
    static func inScope(along chain: [IAMNode], on db: any Database) async throws -> [IAMPolicy] {
        let organizationIDs = chain.filter { $0.type == .organization }.map(\.id)
        let projectIDs = chain.filter { $0.type == .project }.map(\.id)
        guard !organizationIDs.isEmpty || !projectIDs.isEmpty else { return [] }
        return try await IAMPolicy.query(on: db)
            .filter(\.$enabled == true)
            .group(.or) { anyOwner in
                if !organizationIDs.isEmpty {
                    anyOwner.group(.and) { owner in
                        owner.filter(\.$ownerType == IAMRoleOwnerType.organization.rawValue)
                        owner.filter(\.$ownerID ~~ organizationIDs)
                    }
                }
                if !projectIDs.isEmpty {
                    anyOwner.group(.and) { owner in
                        owner.filter(\.$ownerType == IAMRoleOwnerType.project.rawValue)
                        owner.filter(\.$ownerID ~~ projectIDs)
                    }
                }
            }
            .sort(\.$name)
            .all()
    }

    // MARK: - Writes

    /// Insert a policy row, translating a name collision into a `409`.
    static func create(
        id: UUID,
        name: String,
        description: String?,
        ownerType: IAMRoleOwnerType,
        ownerID: UUID,
        prepared: Prepared,
        createdBy: UUID?,
        enabled: Bool,
        on db: any Database
    ) async throws -> IAMPolicy {
        guard IAMRoleOwnerType.creatableOwners.contains(ownerType) else {
            throw PolicyError.uncreatableOwnerType(ownerType.rawValue)
        }
        try await ProjectTransferIAM.lockForWrite(chain: prepared.resourceChain, on: db)
        let policy = IAMPolicy(
            id: id,
            name: name,
            description: description,
            ownerType: ownerType,
            ownerID: ownerID,
            cedarText: prepared.cedarText,
            effect: prepared.effect,
            enabled: enabled,
            createdBy: createdBy
        )
        do {
            try await policy.create(on: db)
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw PolicyError.duplicateName(name)
        }
        return policy
    }

    /// Delete every policy a node owns, returning how many went.
    ///
    /// Called from the org and project delete cascades: a policy outliving its
    /// owner would be attributable to nothing in every listing while still
    /// contributing a permit or forbid to the compiled set.
    @discardableResult
    static func deleteOwned(
        by ownerType: IAMRoleOwnerType, ownerID: UUID, on db: any Database
    ) async throws -> Int {
        // Count, then delete — the caller only needs the tally (to decide
        // whether the cascade bumps the policy-set version), so there is no
        // reason to materialize every row's `cedar_text` first.
        let count = try await IAMPolicy.query(on: db)
            .filter(\.$ownerType == ownerType.rawValue)
            .filter(\.$ownerID == ownerID)
            .count()
        guard count > 0 else { return 0 }
        try await IAMPolicy.query(on: db)
            .filter(\.$ownerType == ownerType.rawValue)
            .filter(\.$ownerID == ownerID)
            .delete()
        return count
    }
}

/// Why an authored-policy write was refused, beyond what the Cedar text itself
/// says (`CedarAuthoredPolicyTextError`).
enum PolicyError: Error, AbortError, Equatable {
    case emptyCedarText
    case uncreatableOwnerType(String)
    case unknownOwner(String)
    case unscopedResource
    case principalResourceScope(String)
    case outOfScope(owner: String, resource: String)
    case platformAction
    case locksOutPolicyAdministration
    case duplicateName(String)
    case rejectedByCedar(String)

    var status: HTTPResponseStatus {
        switch self {
        case .emptyCedarText, .uncreatableOwnerType, .unscopedResource, .principalResourceScope,
            .outOfScope, .platformAction, .locksOutPolicyAdministration, .rejectedByCedar:
            return .badRequest
        case .unknownOwner:
            return .notFound
        case .duplicateName:
            return .conflict
        }
    }

    var reason: String {
        switch self {
        case .emptyCedarText:
            return "A policy needs 'cedarText' — the Cedar permit or forbid to store."
        case .uncreatableOwnerType(let type):
            return
                "Authored policies are owned by an organization or a project; '\(type)' is not one of those."
        case .unknownOwner(let owner):
            return "No such policy owner: \(owner)."
        case .unscopedResource:
            return
                "A policy's resource scope must name a concrete resource inside its owner — `resource == <Type>::\"<id>\"` or `resource in <Type>::\"<id>\"`. An unscoped `resource` would reach every resource of that type across every organization."
        case .principalResourceScope(let type):
            return
                "The policy's resource scope names '\(type)', which is a principal, not a resource. Scope the policy to a resource inside its owner."
        case .outOfScope(let owner, let resource):
            return
                "The policy's resource scope (\(resource)) is not inside its owner (\(owner)). An org or project admin can only author policies that reach their own subtree."
        case .duplicateName(let name):
            return "A policy named '\(name)' already exists for this owner."
        case .locksOutPolicyAdministration:
            return
                "A policy cannot unconditionally forbid 'iam:setPolicy' for everyone. Narrow its principals or actions so an administrator can remove it."
        case .platformAction:
            return IAMRoleRegistry.platformActionReason
        case .rejectedByCedar(let detail):
            return "Cedar rejected the policy: \(detail)"
        }
    }
}
