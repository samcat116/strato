import Foundation
import StratoAPITypes
import Vapor
import Fluent

struct OrganizationalUnitController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let organizations = routes.grouped("api", "organizations")

        // OU routes under organization context
        organizations.group(":organizationID") { org in
            let ous = org.grouped("ous")
            ous.get(use: index)
            ous.post(use: create)

            ous.group(":ouID") { ou in
                ou.get(use: show)
                ou.put(use: update)
                ou.delete(use: delete)
                ou.get("tree", use: getTree)
                ou.post("move", use: move)

                // Sub-OU operations
                let subOUs = ou.grouped("ous")
                subOUs.get(use: indexSubOUs)
                subOUs.post(use: createSubOU)
            }
        }
    }

    // MARK: - OU CRUD Operations

    func index(req: Request) async throws -> [OrganizationalUnitResponse] {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        // Verify user has access to organization
        try await OrganizationAccessService.requireMember(organizationID: organizationID, on: req)

        // Get all OUs in the organization (top-level only)
        let ous = try await OrganizationalUnit.query(on: req.db)
            .filter(\.$organization.$id, .equal, organizationID)
            .filter(\.$parentOU.$id == nil)  // Only top-level OUs
            .sort(\.$name)
            .all()

        return try await Self.responses(for: try await Self.readable(ous, on: req), on: req.db)
    }

    func show(req: Request) async throws -> OrganizationalUnitResponse {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or folder ID")
        let ouID = try req.requireUUIDParameter("ouID", reason: "Invalid organization or folder ID")

        // Verify user has access to organization
        try await OrganizationAccessService.requireMember(organizationID: organizationID, on: req)

        guard let ou = try await OrganizationalUnit.find(ouID, on: req.db) else {
            throw Abort(.notFound, reason: "Folder not found")
        }

        // Verify OU belongs to the organization
        if ou.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Folder does not belong to the specified organization")
        }

        // Membership reaches the organization, not the folders in it (STR-371):
        // knowing a folder's id is not a grant to read it.
        try await Self.requireReadable(ou, on: req)

        // Counts over all children, as the list endpoints report them.
        let childOuCount = try await OrganizationalUnit.query(on: req.db)
            .filter(\.$parentOU.$id, .equal, ouID)
            .count()

        let projectCount = try await Project.query(on: req.db)
            .filter(\.$organizationalUnit.$id, .equal, ouID)
            .count()

        return OrganizationalUnitResponse(
            from: ou,
            childOuCount: Int(childOuCount),
            projectCount: Int(projectCount)
        )
    }

    func create(req: Request) async throws -> OrganizationalUnitResponse {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        let createRequest = try req.content.decodeValidated(CreateOrganizationalUnitRequest.self)

        // Gate on the organization first, so a caller without the action learns
        // nothing about the parent id they named.
        try await OrganizationAccessService.requireOrganizationAction(
            "folder:create", organizationID: organizationID, on: req)

        // Validate parent OU if specified
        var parentOU: OrganizationalUnit?
        if let parentOUID = createRequest.parentOuId {
            guard let parent = try await OrganizationalUnit.find(parentOUID, on: req.db) else {
                throw Abort(.badRequest, reason: "Parent folder not found")
            }

            // Verify parent belongs to same organization
            if parent.$organization.id != organizationID {
                throw Abort(.badRequest, reason: "Parent folder must belong to the same organization")
            }

            try await OrganizationAccessService.requireFolderAction(
                "folder:create", organizationID: organizationID,
                target: IAMNode(type: .organizationalUnit, id: parentOUID), on: req)
            parentOU = parent
        }

        // Check for name uniqueness within parent scope
        let query = OrganizationalUnit.query(on: req.db)
            .filter(\.$organization.$id, .equal, organizationID)
            .filter(\.$name, .equal, createRequest.name)

        if let parentOUID = createRequest.parentOuId {
            query.filter(\.$parentOU.$id, .equal, parentOUID)
        } else {
            query.filter(\.$parentOU.$id == nil)
        }

        let existingOU = try await query.first()
        if existingOU != nil {
            throw Abort(.conflict, reason: "Folder name already exists in this scope")
        }

        // Calculate depth and path
        let depth = try await Self.calculateDepth(parentOU: parentOU, on: req.db)

        // Create OU
        let ou = OrganizationalUnit(
            name: createRequest.name,
            description: createRequest.description,
            organizationID: organizationID,
            parentOUID: createRequest.parentOuId,
            path: "",  // Will be updated after save
            depth: depth
        )

        try await ou.save(on: req.db)

        // Update path with actual ID
        ou.path = try await ou.buildPath(on: req.db)
        try await ou.save(on: req.db)

        return OrganizationalUnitResponse(from: ou, childOuCount: 0, projectCount: 0)
    }

    func update(req: Request) async throws -> OrganizationalUnitResponse {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or folder ID")
        let ouID = try req.requireUUIDParameter("ouID", reason: "Invalid organization or folder ID")

        let updateRequest = try req.content.decodeValidated(UpdateOrganizationalUnitRequest.self)

        try await OrganizationAccessService.requireOrganizationAction(
            "folder:update", organizationID: organizationID, on: req)

        guard let ou = try await OrganizationalUnit.find(ouID, on: req.db) else {
            throw Abort(.notFound, reason: "Folder not found")
        }

        // Verify OU belongs to organization
        if ou.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Folder does not belong to the specified organization")
        }

        try await OrganizationAccessService.requireFolderAction(
            "folder:update", organizationID: organizationID,
            target: IAMNode(type: .organizationalUnit, id: ouID), on: req)

        // Update fields
        if let name = updateRequest.name {
            // Check name uniqueness in same scope
            let query = OrganizationalUnit.query(on: req.db)
                .filter(\.$organization.$id, .equal, organizationID)
                .filter(\.$name, .equal, name)
                .filter(\.$id, .notEqual, ouID)

            if let parentOUID = ou.$parentOU.id {
                query.filter(\.$parentOU.$id, .equal, parentOUID)
            } else {
                query.filter(\.$parentOU.$id == nil)
            }

            let existingOU = try await query.first()
            if existingOU != nil {
                throw Abort(.conflict, reason: "Folder name already exists in this scope")
            }

            ou.name = name
        }

        if let description = updateRequest.description {
            ou.description = description
        }

        try await ou.save(on: req.db)

        // Get counts for response
        let childOuCount = try await OrganizationalUnit.query(on: req.db)
            .filter(\.$parentOU.$id, .equal, ouID)
            .count()

        let projectCount = try await Project.query(on: req.db)
            .filter(\.$organizationalUnit.$id, .equal, ouID)
            .count()

        return OrganizationalUnitResponse(
            from: ou,
            childOuCount: Int(childOuCount),
            projectCount: Int(projectCount)
        )
    }

    func delete(req: Request) async throws -> HTTPStatus {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or folder ID")
        let ouID = try req.requireUUIDParameter("ouID", reason: "Invalid organization or folder ID")

        try await OrganizationAccessService.requireOrganizationAction(
            "folder:delete", organizationID: organizationID, on: req)

        guard let ou = try await OrganizationalUnit.find(ouID, on: req.db) else {
            throw Abort(.notFound, reason: "Folder not found")
        }

        // Verify OU belongs to organization
        if ou.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Folder does not belong to the specified organization")
        }

        try await OrganizationAccessService.requireFolderAction(
            "folder:delete", organizationID: organizationID,
            target: IAMNode(type: .organizationalUnit, id: ouID), on: req)

        // Check for dependent resources
        let childOUCount = try await OrganizationalUnit.query(on: req.db)
            .filter(\.$parentOU.$id, .equal, ouID)
            .count()

        if childOUCount > 0 {
            throw Abort(
                .conflict, reason: "Cannot delete folder with child folders. Move or delete child folders first.")
        }

        let projectCount = try await Project.query(on: req.db)
            .filter(\.$organizationalUnit.$id, .equal, ouID)
            .count()

        if projectCount > 0 {
            throw Abort(.conflict, reason: "Cannot delete folder with projects. Move or delete projects first.")
        }

        // Bindings have no FK to the node they protect, so the folder's own
        // grants have to go with it. This became load-bearing once folder
        // grants were authorable (STR-109): before that nothing wrote one.
        // The sweep covers the whole cascading subtree, not just this node
        // (STR-137): the checks above and the delete below are not one atomic
        // step, and nested folders and projects cascade rather than restrict.
        // It narrows that window without closing it — see the helper's note on
        // what a row committed after the sweep still gets away with.
        try await req.db.transaction { db in
            try await ResourceBindingCleanup.revokeBindings(forDeletedFolder: ou, on: db)
            try await ou.delete(on: db)
        }
        return .noContent
    }

    // MARK: - Hierarchy Operations

    func getTree(req: Request) async throws -> OrganizationalUnitTreeResponse {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or folder ID")
        let ouID = try req.requireUUIDParameter("ouID", reason: "Invalid organization or folder ID")

        // Verify user has access
        try await OrganizationAccessService.requireMember(organizationID: organizationID, on: req)

        guard let rootOU = try await OrganizationalUnit.find(ouID, on: req.db) else {
            throw Abort(.notFound, reason: "Folder not found")
        }

        // Verify OU belongs to the organization
        if rootOU.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Folder does not belong to the specified organization")
        }

        // The root is decided like `show`, and every descendant on its own node
        // (STR-371): a grant on the root usually reaches the whole subtree, but
        // a guardrail or authored policy can take part of it back.
        try await Self.requireReadable(rootOU, on: req)

        return try await buildOUTree(ou: rootOU, on: req)
    }

    func move(req: Request) async throws -> OrganizationalUnitResponse {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or folder ID")
        let ouID = try req.requireUUIDParameter("ouID", reason: "Invalid organization or folder ID")

        let moveRequest = try req.content.decode(MoveOrganizationalUnitRequest.self)

        try await OrganizationAccessService.requireOrganizationAction(
            "folder:update", organizationID: organizationID, on: req)

        guard let ou = try await OrganizationalUnit.find(ouID, on: req.db) else {
            throw Abort(.notFound, reason: "Folder not found")
        }

        // Verify OU belongs to the organization
        if ou.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Folder does not belong to the specified organization")
        }

        try await OrganizationAccessService.requireFolderAction(
            "folder:update", organizationID: organizationID,
            target: IAMNode(type: .organizationalUnit, id: ouID), on: req)

        // Validate new parent
        var newParent: OrganizationalUnit?
        if let newParentID = moveRequest.newParentOuId {
            guard let parent = try await OrganizationalUnit.find(newParentID, on: req.db) else {
                throw Abort(.badRequest, reason: "New parent folder not found")
            }

            // Verify new parent belongs to same organization
            if parent.$organization.id != organizationID {
                throw Abort(.badRequest, reason: "New parent folder must belong to the same organization")
            }

            // Prevent moving to a descendant (circular reference)
            let descendants = try await ou.descendants(on: req.db)
            if descendants.contains(where: { $0.id == newParentID }) {
                throw Abort(.badRequest, reason: "Cannot move folder to its own descendant")
            }

            newParent = parent
        }

        // Moving a folder under a parent places it there, so the destination is
        // asked the same question a create under it would be.
        try await OrganizationAccessService.requireFolderAction(
            "folder:create", organizationID: organizationID,
            target: moveRequest.newParentOuId.map { IAMNode(type: .organizationalUnit, id: $0) }
                ?? IAMNode(type: .organization, id: organizationID),
            on: req)

        // Update the OU and everything materializing a path beneath it in one
        // transaction: a half-rewritten subtree is drift no reader can detect.
        let previousPath = ou.path
        let previousDepth = ou.depth
        let newDepth = try await Self.calculateDepth(parentOU: newParent, on: req.db)
        try await req.db.transaction { db in
            ou.$parentOU.id = moveRequest.newParentOuId
            ou.depth = newDepth
            ou.path = try await ou.buildPath(on: db)
            try await ou.save(on: db)

            try await Self.updateSubtreePaths(
                of: ou, previousPath: previousPath, previousDepth: previousDepth, on: db)
        }

        // Get counts for response
        let childOuCount = try await OrganizationalUnit.query(on: req.db)
            .filter(\.$parentOU.$id, .equal, ouID)
            .count()

        let projectCount = try await Project.query(on: req.db)
            .filter(\.$organizationalUnit.$id, .equal, ouID)
            .count()

        return OrganizationalUnitResponse(
            from: ou,
            childOuCount: Int(childOuCount),
            projectCount: Int(projectCount)
        )
    }

    func indexSubOUs(req: Request) async throws -> [OrganizationalUnitResponse] {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or folder ID")
        let ouID = try req.requireUUIDParameter("ouID", reason: "Invalid organization or folder ID")

        // Verify user has access
        try await OrganizationAccessService.requireMember(organizationID: organizationID, on: req)

        guard let parentOU = try await OrganizationalUnit.find(ouID, on: req.db) else {
            throw Abort(.notFound, reason: "Folder not found")
        }

        // Verify OU belongs to the organization
        if parentOU.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Folder does not belong to the specified organization")
        }

        // Get sub-OUs
        let subOUs = try await OrganizationalUnit.query(on: req.db)
            .filter(\.$parentOU.$id, .equal, ouID)
            .sort(\.$name)
            .all()

        return try await Self.responses(for: try await Self.readable(subOUs, on: req), on: req.db)
    }

    func createSubOU(req: Request) async throws -> OrganizationalUnitResponse {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or folder ID")
        let parentOUID = try req.requireUUIDParameter("ouID", reason: "Invalid organization or folder ID")

        let createRequest = try req.content.decodeValidated(CreateOrganizationalUnitRequest.self)

        try await OrganizationAccessService.requireOrganizationAction(
            "folder:create", organizationID: organizationID, on: req)

        // Validate parent OU exists and belongs to organization
        guard let parentOU = try await OrganizationalUnit.find(parentOUID, on: req.db) else {
            throw Abort(.badRequest, reason: "Parent folder not found")
        }

        // Verify parent belongs to same organization
        if parentOU.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Parent folder must belong to the same organization")
        }

        try await OrganizationAccessService.requireFolderAction(
            "folder:create", organizationID: organizationID,
            target: IAMNode(type: .organizationalUnit, id: parentOUID), on: req)

        // Check for name uniqueness within parent scope
        let existingOU = try await OrganizationalUnit.query(on: req.db)
            .filter(\.$organization.$id, .equal, organizationID)
            .filter(\.$name, .equal, createRequest.name)
            .filter(\.$parentOU.$id, .equal, parentOUID)
            .first()

        if existingOU != nil {
            throw Abort(.conflict, reason: "Folder name already exists in this scope")
        }

        // Calculate depth
        let depth = parentOU.depth + 1

        // Create OU
        let ou = OrganizationalUnit(
            name: createRequest.name,
            description: createRequest.description,
            organizationID: organizationID,
            parentOUID: parentOUID,
            path: "",  // Will be updated after save
            depth: depth
        )

        try await ou.save(on: req.db)

        // Update path with actual ID
        ou.path = try await ou.buildPath(on: req.db)
        try await ou.save(on: req.db)

        return OrganizationalUnitResponse(from: ou, childOuCount: 0, projectCount: 0)
    }

    // MARK: - Helper Methods

    private static func calculateDepth(parentOU: OrganizationalUnit?, on db: Database) async throws -> Int {
        if let parent = parentOU {
            return parent.depth + 1
        }
        return 0
    }

    /// The folders the caller may read, decided in one batch.
    ///
    /// Reaching the organization is not reaching what is inside it (issue #870):
    /// the `view_organization` gate the list handlers open with is satisfied by
    /// bare membership, which grants `org:read` and `project:create` and nothing
    /// below — so without this the folder structure of the whole organization is
    /// enumerable by any member.
    ///
    /// The counts each response carries are still counts over *all* children —
    /// they say how much is in a folder the caller may already read, not what.
    private static func readable(
        _ folders: [OrganizationalUnit], on req: Request
    ) async throws -> [OrganizationalUnit] {
        let nodes = folders.compactMap { folder in
            folder.id.map { IAMNode(type: .organizationalUnit, id: $0) }
        }
        guard !nodes.isEmpty else { return [] }
        let allowed = Set(try await req.canFilter("folder:read", on: nodes).map(\.id))
        return folders.filter { folder in folder.id.map(allowed.contains) ?? false }
    }

    /// Throws `.forbidden` unless the caller may read `folder`.
    ///
    /// The refusal carries nothing about the folder: not its name, its
    /// description, or how much is in it.
    private static func requireReadable(_ folder: OrganizationalUnit, on req: Request) async throws {
        let folderID = try folder.requireID()
        guard try await req.can("folder:read", on: IAMNode(type: .organizationalUnit, id: folderID)) else {
            throw Abort(.forbidden, reason: "Folder access required")
        }
    }

    private static func responses(
        for ous: [OrganizationalUnit],
        on db: Database
    ) async throws -> [OrganizationalUnitResponse] {
        let ouIDs = ous.compactMap { $0.id }
        let childCounts = try await OrganizationalUnit.counts(groupedBy: \.$parentOU, in: ouIDs, on: db)
        let projectCounts = try await Project.counts(groupedBy: \.$organizationalUnit, in: ouIDs, on: db)

        return ous.map { ou in
            OrganizationalUnitResponse(
                from: ou,
                childOuCount: ou.id.flatMap { childCounts[$0] } ?? 0,
                projectCount: ou.id.flatMap { projectCounts[$0] } ?? 0
            )
        }
    }

    /// The subtree rooted at `ou`, narrowed to the folders the caller may read.
    ///
    /// One load of the descendants, one batched `folder:read` decision over
    /// them, and one grouped project count over what survives. The recursion
    /// this replaced cost two queries per folder, so a deep tree paid for its
    /// own shape on every request. Descendants come from the materialized
    /// `path` the folder already carries.
    ///
    /// The root has already been decided by the caller. A descendant the caller
    /// may not read is elided, the way a breadcrumb elides an unreadable
    /// ancestor (`HierarchyPathResolver.visibleComponents`): its name,
    /// description and project count never appear, and nothing marks the gap.
    /// A readable folder beneath it is hoisted to its nearest readable
    /// ancestor, so a grant further down the tree is not lost to a hidden
    /// folder above it. Its own `path` and `depth` still describe where it
    /// really sits; that is the materialized path any reader of the folder
    /// already gets from `show`.
    ///
    /// Each surviving node's `projectCount` counts the projects directly in it,
    /// as `show` and the list endpoints do: how much is in a folder the caller
    /// may read, not what.
    private func buildOUTree(ou: OrganizationalUnit, on req: Request) async throws
        -> OrganizationalUnitTreeResponse
    {
        let rootID = try ou.requireID()
        let descendants = try await ou.descendants(on: req.db)
        let readableIDs = Set(
            try await req.canFilter(
                "folder:read",
                on: descendants.compactMap { folder in folder.id.map { IAMNode(type: .organizationalUnit, id: $0) } }
            ).map(\.id))
        let visible = descendants.filter { folder in folder.id.map(readableIDs.contains) ?? false }

        let projectCounts = try await Project.counts(
            groupedBy: \.$organizationalUnit, in: [rootID] + visible.compactMap { $0.id }, on: req.db)

        // Every descendant's parent, readable or not, so a visible folder can
        // walk up past hidden ones to the nearest node that is shown.
        let parentByID = Dictionary(
            descendants.compactMap { folder in folder.id.map { ($0, folder.$parentOU.id) } },
            uniquingKeysWith: { first, _ in first })
        let shownIDs = readableIDs.union([rootID])
        func nearestShownAncestor(of folder: OrganizationalUnit) -> UUID? {
            var current = folder.$parentOU.id
            while let id = current {
                if shownIDs.contains(id) { return id }
                // An id outside the loaded subtree means the walk has left it;
                // `descendants` is everything under the root, so that is a
                // drifted path, and the folder is left out rather than guessed at.
                guard let parent = parentByID[id] else { return nil }
                current = parent
            }
            return nil
        }

        var childrenByParent: [UUID: [OrganizationalUnit]] = [:]
        for folder in visible {
            guard let parentID = nearestShownAncestor(of: folder) else { continue }
            childrenByParent[parentID, default: []].append(folder)
        }

        func tree(_ node: OrganizationalUnit) -> OrganizationalUnitTreeResponse {
            let children = node.id.map { childrenByParent[$0] ?? [] } ?? []
            return OrganizationalUnitTreeResponse(
                id: node.id,
                name: node.name,
                description: node.description,
                path: node.path,
                depth: node.depth,
                projectCount: node.id.flatMap { projectCounts[$0] } ?? 0,
                children: children.map(tree)
            )
        }
        return tree(ou)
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
    private static func updateSubtreePaths(
        of ou: OrganizationalUnit, previousPath: String, previousDepth: Int, on db: Database
    ) async throws {
        let descendants = try await OrganizationalUnit.descendants(ofPath: previousPath, on: db)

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

// MARK: - Additional DTOs

struct MoveOrganizationalUnitRequest: Content {
    let newParentOuId: UUID?
}

struct OrganizationalUnitTreeResponse: Content {
    let id: UUID?
    let name: String
    let description: String
    let path: String
    let depth: Int
    let projectCount: Int
    let children: [OrganizationalUnitTreeResponse]
}
