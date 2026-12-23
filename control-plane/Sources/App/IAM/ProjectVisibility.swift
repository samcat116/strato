import Fluent
import Foundation
import Vapor

/// Narrows project-scoped list queries when no `project_id` is supplied
/// (issue #688). SQL derives a conservative superset from the caller's grants;
/// the evaluator still decides every candidate, so guardrails, authored
/// policies, conditions, and truncated ancestor chains retain the final say.
struct ProjectVisibility: Sendable {

    /// The projects to narrow a row query to, or nil when no bound can be
    /// derived and the query must not be narrowed at all.
    ///
    /// Nil means "every project is a candidate", not "everything is visible":
    /// a system admin, whom `platform-system-admin` allows everywhere, still
    /// has each project they see decided below — a tier-2 guardrail narrows an
    /// admin's list the same way it narrows anyone's.
    let candidateProjectIDs: [UUID]?

    /// True when narrowing found nothing: no project is reachable.
    var reachesNoProject: Bool { candidateProjectIDs?.isEmpty ?? false }

    /// Whether a list made up only of project-scoped rows can answer "none"
    /// without querying. When it can, the empty scope goes through the
    /// evaluator's batch path, so the default-deny middleware's handler
    /// assertion sees the list as scoped.
    ///
    /// This is the caller's statement, not `resolve`'s: a list that also holds
    /// rows this scope says nothing about (organization and folder quotas)
    /// still owes a decision on those, and reads `reachesNoProject` instead.
    func listsNoRows(on req: Request) async throws -> Bool {
        guard reachesNoProject else { return false }
        _ = try await req.canFilter("project:read", on: [])
        return true
    }

    // MARK: - Narrowing

    /// Resolve the caller's candidate projects.
    static func resolve(on req: Request) async throws -> ProjectVisibility {
        guard let user = req.auth.get(User.self), let userID = user.id else {
            throw Abort(.unauthorized)
        }

        // Cached for the request (#686): every check this endpoint goes on to
        // make reads the same facts.
        let facts = try await IAMUserFacts.load(userID: userID, cache: req.iamCache, on: req.db)
        // The one `isSystemAdmin` read outside the evaluator that is not a
        // widening (docs/architecture/iam.md): an admin's reach is the tier-1
        // policy, not a binding, so a bindings-derived candidate set would be
        // *empty* and would hide rows the evaluator allows. Skipping the
        // narrowing can only put more projects in front of `req.can`, and
        // every one of them is still decided there — which is what keeps a
        // tier-2 guardrail able to narrow an admin's list.
        guard !facts.isSystemAdmin else { return ProjectVisibility(candidateProjectIDs: nil) }

        var containers = try await boundNodes(
            userID: userID, groupIDs: facts.groupIDs, types: containerTypes, on: req.db)
        guard let authored = try await authoredPermitScopes(action: "project:read", leafType: nil, on: req) else {
            // An authored permit whose reach cannot be bounded. Widening to
            // "no narrowing" is the only safe answer; the evaluator still
            // decides every project the rows land in.
            return ProjectVisibility(candidateProjectIDs: nil)
        }
        containers.formUnion(authored)

        return ProjectVisibility(candidateProjectIDs: try await projects(under: containers, on: req.db))
    }

    /// The containers a project can sit under, and the ones a binding on which
    /// reaches every project beneath it.
    private static let containerTypes: [IAMNodeType] = [.organization, .organizationalUnit, .project]

    /// A conservative superset of the leaves of one type (VMs, say) the caller
    /// could `action` on: every leaf in a project under a container they hold
    /// a binding on, plus every leaf bound to them directly (STR-346).
    struct LeafCandidates: Sendable, Equatable {
        let projectIDs: [UUID]
        let leafIDs: [UUID]

        var isEmpty: Bool { projectIDs.isEmpty && leafIDs.isEmpty }
    }

    /// Resolve the caller's candidate leaves of `leafType` for `action`, or nil
    /// when no bound can be derived and the query must not be narrowed.
    ///
    /// The same derivation as `resolve(on:)`, with the bindings and authored
    /// permit scopes that sit on individual leaves added back: a role on one
    /// VM grants on that VM, so it is a candidate even when nothing above it
    /// is. Nil for a system admin (tier-1 reach, not a binding) and for a
    /// principal that is not a user (workloads and service accounts are not
    /// in this derivation); the evaluator still decides every candidate.
    static func leafCandidates(
        action: String, leafType: IAMNodeType, on req: Request
    ) async throws -> LeafCandidates? {
        guard let user = req.auth.get(User.self), let userID = user.id else { return nil }
        let facts = try await IAMUserFacts.load(userID: userID, cache: req.iamCache, on: req.db)
        guard !facts.isSystemAdmin else { return nil }

        var nodes = try await boundNodes(
            userID: userID, groupIDs: facts.groupIDs, types: containerTypes + [leafType], on: req.db)
        guard let authored = try await authoredPermitScopes(action: action, leafType: leafType, on: req) else {
            return nil
        }
        nodes.formUnion(authored)

        let containers = nodes.filter { containerTypes.contains($0.type) }
        let leaves = nodes.filter { $0.type == leafType }.map(\.id)
        return LeafCandidates(
            projectIDs: try await projects(under: containers, on: req.db),
            leafIDs: leaves.sorted { $0.uuidString < $1.uuidString })
    }

    /// The org, folder, and project nodes the caller's active role bindings
    /// hang on — theirs and their groups'.
    ///
    /// Deliberately unfiltered by role: which actions a role carries is the
    /// compiled set's business, and narrowing here on a second reading of the
    /// role rows would be exactly the parallel model this type avoids. A
    /// binding whose role does not grant `project:read` costs one candidate
    /// that the evaluator then denies. Conditioned bindings are kept for the
    /// same reason — the slice loader skips them (under-granting), and a
    /// superset must not anticipate that.
    ///
    /// Bindings on individual resources (a VM, a volume) are not containers:
    /// they grant on that resource, and nothing above it, so they make no
    /// project visible. `leafCandidates` asks for them by type, since they do
    /// make that one resource a candidate.
    private static func boundNodes(
        userID: UUID, groupIDs: [UUID], types: [IAMNodeType], on db: any Database
    ) async throws -> Set<IAMNode> {
        var principals: [(IAMPrincipalType, UUID)] = [(.user, userID)]
        principals += groupIDs.map { (IAMPrincipalType.group, $0) }

        let bindings = try await RoleBinding.query(on: db)
            .group(.or) { anyPrincipal in
                for (type, id) in principals {
                    anyPrincipal.group(.and) { thisPrincipal in
                        thisPrincipal.filter(\.$principalType == type.rawValue)
                        thisPrincipal.filter(\.$principalID == id)
                    }
                }
            }
            .filter(\.$nodeType ~~ types.map(\.rawValue))
            .active()
            .all()

        return Set(
            bindings.compactMap { binding in
                IAMNodeType(rawValue: binding.nodeType).map { IAMNode(type: $0, id: binding.nodeID) }
            })
    }

    /// The nodes authored permit policies (issue #606) could grant `action`
    /// on or inside — containers, plus individual leaves of `leafType` — or
    /// nil when one of them cannot be bounded.
    ///
    /// A reverse lookup cannot enumerate an authored policy's principals (the
    /// caveat `WhoCanService` reports for the same reason), so every enabled
    /// permit that could cover the action is assumed to reach this caller and
    /// its resource scope is added as a candidate container. The scope is
    /// always a concrete node — `PolicyStore` refuses an unscoped `resource` on
    /// write — so this widens by a bounded amount rather than to the fleet.
    ///
    /// Gated on the compiled set's own authored-policy count, which is also
    /// what makes the gate exact rather than an optimisation: a policy this
    /// replica has not compiled yet cannot allow anything either, so skipping
    /// the query when the set has none can never drop a grant Cedar would make.
    private static func authoredPermitScopes(
        action: String, leafType: IAMNodeType?, on req: Request
    ) async throws -> Set<IAMNode>? {
        let built = try await IAMDecisionEngine.compiledSet(req.application)
        guard built.authoredPolicyCount > 0 else { return [] }

        let policies = try await IAMPolicy.query(on: req.db)
            .filter(\.$enabled == true)
            .filter(\.$effect == IAMPolicyEffect.permit.rawValue)
            .all()

        var containers: Set<IAMNode> = []
        for policy in policies {
            guard let id = policy.id,
                let shape = try? CedarAuthoredPolicyInspector.describe(
                    cedarText: policy.cedarText, policyID: PolicyDescriptor.policyID(id))
            else {
                // Unparseable text is not in the compiled set either, so it
                // grants nothing and needs no candidate.
                continue
            }
            guard shape.actionScope.couldMatch(action) else { continue }
            guard let scope = shape.resourceScope, let nodeType = scope.type.nodeType else { return nil }
            guard containerTypes.contains(nodeType) || nodeType == leafType else {
                // A scope pinned to some other resource below a project cannot
                // permit acting on the project itself, or on this leaf type.
                continue
            }
            containers.insert(IAMNode(type: nodeType, id: scope.id))
        }
        return containers
    }

    /// Every project inside the given containers: the projects named directly,
    /// plus those hanging off the organizations and folders (folder subtrees
    /// included, via the materialized `path`).
    private static func projects(under containers: Set<IAMNode>, on db: any Database) async throws -> [UUID] {
        let organizationIDs = containers.filter { $0.type == .organization }.map(\.id)
        let folderIDs = containers.filter { $0.type == .organizationalUnit }.map(\.id)
        let projectIDs = containers.filter { $0.type == .project }.map(\.id)
        guard !organizationIDs.isEmpty || !folderIDs.isEmpty || !projectIDs.isEmpty else { return [] }

        // A project belongs to exactly one of an organization or a folder
        // (`Project.validate`), so reaching an org's projects means reaching
        // its folders' too. One query collects both: every folder in a
        // candidate org, and every folder at or beneath a candidate folder —
        // the `path` (`/orgId/ouId/…/selfId`) contains a folder's own id, so
        // the prefix match covers the folder itself.
        var descendantFolderIDs: [UUID] = []
        if !organizationIDs.isEmpty || !folderIDs.isEmpty {
            descendantFolderIDs = try await OrganizationalUnit.query(on: db)
                .group(.or) { anyFolder in
                    if !organizationIDs.isEmpty {
                        anyFolder.filter(\.$organization.$id ~~ organizationIDs)
                    }
                    for folderID in folderIDs {
                        anyFolder.filter(\.$path ~~ folderID.uuidString)
                    }
                }
                .all()
                .compactMap(\.id)
        }
        let allFolderIDs = Array(Set(folderIDs).union(descendantFolderIDs))

        return try await Project.query(on: db)
            .group(.or) { anyProject in
                if !organizationIDs.isEmpty {
                    anyProject.filter(\.$organization.$id ~~ organizationIDs)
                }
                if !allFolderIDs.isEmpty {
                    anyProject.filter(\.$organizationalUnit.$id ~~ allFolderIDs)
                }
                if !projectIDs.isEmpty {
                    anyProject.filter(\.$id ~~ projectIDs)
                }
            }
            .all()
            .compactMap(\.id)
    }

    // MARK: - Deciding

    /// The projects among `projectIDs` the caller may actually read, decided by
    /// the evaluator in one batch (#687).
    ///
    /// This is the residue the SQL narrowing above deliberately leaves to the
    /// evaluator, so it is exactly the shape batching exists for: one decision
    /// per surviving project, all of them sharing a single entity-slice load.
    ///
    /// `project:read` is what the item routes' `view_project` translates to, and
    /// the request memo is keyed on the *translated* action — so a list-scoping
    /// decision and the object check that follows it remain the same question,
    /// answered once (#686).
    func readableProjects(
        among projectIDs: some Sequence<UUID>, on req: Request
    ) async throws -> Set<UUID> {
        let nodes = Set(projectIDs).map { IAMNode(type: .project, id: $0) }
        return Set(try await req.canFilter("project:read", on: nodes).map(\.id))
    }

    /// The rows whose project the caller may read.
    func readableRows<Row>(
        _ rows: [Row], projectID: (Row) -> UUID, on req: Request
    ) async throws -> [Row] {
        let readable = try await readableProjects(among: rows.map(projectID), on: req)
        return rows.filter { readable.contains(projectID($0)) }
    }
}
