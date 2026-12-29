import Fluent
import Foundation
import Vapor

/// Folder creates and moves: the only writers of a folder's parent link, and
/// so the place the tree's invariants are enforced.
///
/// - The parent links are acyclic (STR-372).
/// - No folder is deeper than ``OrganizationalUnit/maxDepth`` (STR-373), so
///   every resource's ancestor chain fits inside the authorization walk.
///
/// Both are checked inside the write's transaction, after taking the
/// organization's `folder_tree` advisory lock, so a concurrent create or move
/// cannot invalidate a check before it commits.
enum FolderTreeService {
    /// Where a move goes: each end with everything above it, nearest first.
    struct Route: Equatable, Sendable {
        let from: [IAMNode]
        let to: [IAMNode]

        /// The places the folder is below now and won't be after the move. Their
        /// roles and guardrails stop applying to it.
        var left: [IAMNode] { from.filter { !to.contains($0) } }
    }

    /// Serializes folder creates and moves within one organization. Taken
    /// first in the transaction, before any folder row is read, so every check
    /// after it sees the moves that committed while this one waited. A write whose
    /// permission comes from the folders above takes it too.
    static func lockFolderTree(organizationID: UUID, on db: Database) async throws {
        try await AdvisoryLock.acquireTransactionLock(.object(.folderTree, id: organizationID), on: db)
    }

    /// Where a folder lands under `parentID` (nil for the organization root),
    /// read through the parent links inside the caller's locked transaction.
    ///
    /// Refuses a parent that is `folderID` itself or one of its descendants (a
    /// cycle), a parent that has left the organization, and a depth past
    /// ``OrganizationalUnit/maxDepth``. A parent whose own chain is already
    /// corrupt is refused with ``FolderChainCorruption``: nothing is written
    /// beneath a chain that never reaches the organization.
    private static func placement(
        of folderID: UUID?, under parentID: UUID?, organizationID: UUID, on db: Database
    ) async throws -> (depth: Int, path: String, ancestorIDs: [UUID]) {
        guard let parentID else {
            let path = folderID.map {
                OrganizationalUnit.path(under: OrganizationalUnit.organizationPath(organizationID), folderID: $0)
            }
            return (0, path ?? "", [])
        }
        if parentID == folderID {
            throw Abort(.badRequest, reason: "Cannot move a folder under itself")
        }

        let chain = try await OrganizationalUnit.chain(startingAt: parentID, on: db)
        guard let parent = chain.first, parent.$organization.id == organizationID else {
            throw Abort(.badRequest, reason: "Parent folder not found")
        }
        if let folderID, chain.contains(where: { $0.id == folderID }) {
            throw Abort(.badRequest, reason: "Cannot move folder to its own descendant")
        }
        // The top of the chain must sit at the organization root. A walk that
        // stopped early hit a link to a folder with no row, which the foreign
        // key forbids; the walk itself throws for loops and runaway chains.
        if let missingID = chain.last?.$parentOU.id {
            throw FolderChainCorruption(folderID: parentID, kind: .missingAncestor(missingID))
        }

        let depth = chain.count
        try requireSupportedDepth(depth)
        let ancestorIDs = try chain.reversed().map { try $0.requireID() }
        var path = OrganizationalUnit.organizationPath(organizationID)
        for id in ancestorIDs { path = OrganizationalUnit.path(under: path, folderID: id) }
        if let folderID { path = OrganizationalUnit.path(under: path, folderID: folderID) }
        return (depth, path, ancestorIDs)
    }

    /// Refuses a folder deeper than the supported bound (STR-373).
    private static func requireSupportedDepth(_ depth: Int) throws {
        guard depth <= OrganizationalUnit.maxDepth else {
            throw Abort(
                .badRequest,
                reason: "Folders can nest at most \(OrganizationalUnit.maxDepth + 1) levels deep")
        }
    }

    /// The number of folder components a stored path names below the
    /// organization: depth + 1 for a consistent folder path.
    private static func pathLevels(_ path: String) -> Int {
        max(path.split(separator: "/").count - 1, 0)
    }

    /// Creates a folder under `parentID` (nil for the organization root).
    ///
    /// The name check, the depth check and the insert run in one transaction
    /// under the organization's folder-tree lock, so a concurrent move cannot
    /// push the parent deeper between the check and the insert (STR-373).
    static func create(
        name: String, description: String, labels: AuthorizedInitialLabels? = nil, annotations: [String: String] = [:],
        organizationID: UUID, parentID: UUID?, actor: MutationActor, on db: Database
    ) async throws -> OrganizationalUnit {
        try await db.transaction { db in
            try await lockFolderTree(organizationID: organizationID, on: db)

            // Check for name uniqueness within parent scope
            let query = OrganizationalUnit.query(on: db)
                .filter(\.$organization.$id, .equal, organizationID)
                .filter(\.$name, .equal, name)
            if let parentID {
                query.filter(\.$parentOU.$id, .equal, parentID)
            } else {
                query.filter(\.$parentOU.$id == nil)
            }
            if try await query.first() != nil {
                throw Abort(.conflict, reason: "Folder name already exists in this scope")
            }

            let folderID = UUID()
            let placement = try await Self.placement(
                of: folderID, under: parentID, organizationID: organizationID, on: db)
            let ou = OrganizationalUnit(
                id: folderID,
                name: name,
                description: description,
                organizationID: organizationID,
                parentOUID: parentID,
                path: placement.path,
                depth: placement.depth,
                annotations: annotations
            )
            try await ou.save(labelsBy: actor, authorized: labels, on: db)
            return ou
        }
    }

    /// Moves `folderID` under `newParentID` (nil for the organization root) and
    /// rewrites the materialized path and depth of everything beneath it.
    ///
    /// Validated and written in one transaction, under the organization's
    /// folder-tree lock: the ancestry and depth checks read the tree as it is
    /// when the move commits, not as it was when the request arrived. Two moves
    /// that are each legal alone (A under B, B under A) would otherwise both
    /// pass and commit a cycle (STR-372). Everything that materializes a path
    /// beneath the folder is rewritten in the same transaction: a
    /// half-rewritten subtree is drift no reader can detect.
    ///
    /// - Parameter checked: the places the caller was authorized for. The move is
    ///   refused if the tree above either end has changed since.
    ///
    /// Authorization is the caller's: the HTTP route decides it, and the
    /// `reparent-folder` command is the operator's path for a folder whose
    /// stored chain is already corrupt, which authorization refuses outright.
    static func move(
        folderID: UUID, organizationID: UUID, under newParentID: UUID?, checked: Route? = nil,
        labels: AuthorizedLabelMove? = nil, on db: Database
    ) async throws -> OrganizationalUnit {
        return try await db.transaction { db in
            try await lockFolderTree(organizationID: organizationID, on: db)

            guard let ou = try await OrganizationalUnit.find(folderID, on: db),
                ou.$organization.id == organizationID
            else {
                throw Abort(.notFound, reason: "Folder not found")
            }
            let placement = try await Self.placement(
                of: folderID, under: newParentID, organizationID: organizationID, on: db)
            // After the checks that say what is wrong with the move itself.
            if let checked {
                func chain(from parentID: UUID?) async throws -> [IAMNode] {
                    try await IAMResourceTree.ancestors(
                        of: parentID.map { IAMNode(type: .organizationalUnit, id: $0) }
                            ?? IAMNode(type: .organization, id: organizationID), on: db)
                }
                guard try await chain(from: ou.$parentOU.id) == checked.from,
                    try await chain(from: newParentID) == checked.to
                else {
                    throw Abort(.conflict, reason: "The folders above changed in the meantime. Reload and try again.")
                }
            }

            try await labels?.confirm(on: db)

            // The whole subtree moves with the folder, so its deepest member
            // has to fit too (STR-373). Checked before anything is written.
            let previousPath = ou.path
            let previousDepth = ou.depth
            let depthDelta = placement.depth - previousDepth
            let previousLevels = pathLevels(previousPath)
            let descendants = try await OrganizationalUnit.descendants(ofPath: previousPath, on: db)
            var deepest = placement.depth
            for descendant in descendants {
                // Both the depth this move will store and the depth the path
                // says the folder really has, in case the stored one drifted.
                deepest = max(
                    deepest, descendant.depth + depthDelta,
                    placement.depth + pathLevels(descendant.path) - previousLevels)
            }
            try requireSupportedDepth(deepest)

            ou.$parentOU.id = newParentID
            ou.depth = placement.depth
            ou.path = placement.path
            try await ou.save(on: db)

            try await updateSubtreePaths(
                of: ou, descendants: descendants, previousPath: previousPath, previousDepth: previousDepth, on: db)
            return ou
        }
    }

    /// Rewrites the materialized `path` (and `depth`) of everything beneath a
    /// folder that has just moved — descendant folders *and* the projects hanging
    /// off any of them.
    ///
    /// Descendant folders are matched on the path the folder carried *before* the
    /// move: the moved row is already saved with its new path, but its
    /// descendants still extend the old one — that is exactly what this rewrites.
    /// Which is also the whole rewrite: a descendant's path is `previousPath`
    /// followed by its own suffix, so swapping the prefix and shifting the depth
    /// by the same delta the moved folder took is a pure in-memory derivation.
    /// Re-deriving each row from its parent chain instead would cost two walks
    /// per descendant — one `find` per level each for the path and the depth —
    /// with the whole subtree's rows locked for the duration.
    ///
    /// Matching on the *stored* path means this rewrites only the part of the
    /// subtree that is already self-consistent: a descendant folder whose own
    /// path had drifted would be skipped, and its projects with it. The move path
    /// assumes folder paths are consistent; `GET /api/hierarchy/validate` is what
    /// catches a violation, and the boot-time hierarchy repair clears any backlog.
    ///
    /// Projects are matched by parent folder id instead, and the set includes the
    /// moved folder itself: a project directly under it extends the path that
    /// just changed, so leaving it out would strand it (issue #871). Their paths
    /// come from the folder paths already in memory rather than a re-read per
    /// project.
    ///
    /// `descendants` is ``OrganizationalUnit/descendants(ofPath:on:)`` for
    /// `previousPath`, read by the caller in the same transaction.
    private static func updateSubtreePaths(
        of ou: OrganizationalUnit, descendants: [OrganizationalUnit], previousPath: String, previousDepth: Int,
        on db: Database
    ) async throws {
        let depthDelta = ou.depth - previousDepth
        for descendant in descendants {
            // The query selected on this prefix, so the drop is always the old
            // path and nothing else.
            descendant.path = ou.path + descendant.path.dropFirst(previousPath.count)
            descendant.depth += depthDelta
            try await descendant.save(on: db)
        }

        let folderPaths = Dictionary(
            ([ou] + descendants).compactMap { folder in folder.id.map { ($0, folder.path) } },
            uniquingKeysWith: { first, _ in first })
        guard !folderPaths.isEmpty else { return }

        let projects = try await Project.query(on: db)
            .filter(\.$organizationalUnit.$id ~~ Array(folderPaths.keys))
            .all()
        for project in projects {
            guard let projectID = project.id,
                let folderID = project.$organizationalUnit.id,
                let folderPath = folderPaths[folderID]
            else { continue }

            let newPath = Project.path(under: folderPath, projectID: projectID)
            guard newPath != project.path else { continue }
            project.path = newPath
            try await project.save(on: db)
        }
    }
}
