import Fluent
import Foundation
import Vapor

/// Narrows project-scoped list queries when no `project_id` is supplied
/// (issue #688). SQL derives a conservative superset from the caller's grants;
/// the evaluator still decides every candidate, so policies that block,
/// conditions, and truncated ancestor chains retain the final say.
struct ProjectVisibility: Sendable {

    /// The projects to narrow a row query to, or nil when no bound can be
    /// derived and the query must not be narrowed at all.
    ///
    /// Nil means "every project is a candidate", not "everything is visible":
    /// a system admin, whom `platform-system-admin` allows everywhere, still
    /// has each project they see decided below.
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
        let caller = try await CallerBindings.load(on: req)
        // The one `isSystemAdmin` read outside the evaluator that is not a
        // widening (docs/architecture/iam.md): an admin's reach is the tier-1
        // policy, not a binding, so a bindings-derived candidate set would be
        // *empty* and would hide rows the evaluator allows. Skipping the
        // narrowing can only put more projects in front of `req.can`, and
        // every one of them is still decided there.
        guard !caller.isSystemAdmin else { return ProjectVisibility(candidateProjectIDs: nil) }

        // Bindings on individual resources (a VM, a volume) are not asked for:
        // they grant on that resource and nothing above it, so they make no
        // project visible. `leafCandidates` asks for them by type.
        let containers = try await caller.nodes(containerTypes, on: req.db)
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

    /// Resolve the caller's candidate leaves of `leafType`, or nil when no bound
    /// can be derived and the query must not be narrowed.
    ///
    /// The same derivation as `resolve(on:)`, with the bindings that sit on
    /// individual leaves added back: a role on one VM grants on that VM, so it
    /// is a candidate even when nothing above it is. Nil for a system admin (tier-1 reach, not a binding); the evaluator
    /// still decides every candidate.
    static func leafCandidates(
        leafType: IAMNodeType, on req: Request
    ) async throws -> LeafCandidates? {
        let caller = try await CallerBindings.load(on: req)
        guard !caller.isSystemAdmin else { return nil }

        let nodes = try await caller.nodes(containerTypes + [leafType], on: req.db)
        let containers = nodes.filter { containerTypes.contains($0.type) }
        let leaves = nodes.filter { $0.type == leafType }.map(\.id)
        return LeafCandidates(
            projectIDs: try await projects(under: containers, on: req.db),
            leafIDs: leaves.sorted { $0.uuidString < $1.uuidString })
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
