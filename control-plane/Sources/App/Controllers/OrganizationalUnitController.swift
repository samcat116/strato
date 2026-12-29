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
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        // Verify user has access to organization
        try await OrganizationAccessService.requireMember(organizationID: organizationID, on: req)

        // Get all OUs in the organization (top-level only)
        let ous = try await OrganizationalUnit.query(on: req.db)
            .filter(\.$organization.$id, .equal, organizationID)
            .filter(\.$parentOU.$id == nil)  // Only top-level OUs
            .filter(req.metadataFilters())
            .sort(\.$name)
            .all()

        return try await Self.responses(for: try await Self.readable(ous, on: req), on: req.db)
    }

    func show(req: Request) async throws -> OrganizationalUnitResponse {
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
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        let createRequest = try req.content.decodeValidated(CreateOrganizationalUnitRequest.self)

        let container = try await Self.requireCreate(
            in: createRequest.parentOuId, organizationID: organizationID, on: req)
        let labels = try await req.authorizedInitialLabels(
            createRequest.labels, in: container, creatingWith: "folder:create")

        let ou = try await FolderTreeService.create(
            name: createRequest.name, description: createRequest.description,
            labels: labels, annotations: createRequest.annotations ?? [:],
            organizationID: organizationID, parentID: createRequest.parentOuId,
            actor: req.requireMutationActor(), on: req.db)
        return OrganizationalUnitResponse(from: ou, childOuCount: 0, projectCount: 0)
    }

    func update(req: Request) async throws -> OrganizationalUnitResponse {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or folder ID")
        let ouID = try req.requireUUIDParameter("ouID", reason: "Invalid organization or folder ID")

        let updateRequest = try req.content.decodeValidated(UpdateOrganizationalUnitRequest.self)

        let ou = try await Self.requireFolder(ouID, organizationID: organizationID, allowing: "folder:update", on: req)

        let labels = try await req.authorizedLabelChange(
            updateRequest.labels, of: ou, at: IAMNode(type: .organizationalUnit, id: ouID))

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
        if let annotations = updateRequest.annotations { ou.annotations = annotations }

        try await ou.save(labelsBy: req.requireMutationActor(), authorized: labels, on: req.db)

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
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or folder ID")
        let ouID = try req.requireUUIDParameter("ouID", reason: "Invalid organization or folder ID")

        let ou = try await Self.requireFolder(ouID, organizationID: organizationID, allowing: "folder:delete", on: req)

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
            // A policy that names the folder at the same time has to end first.
            guard try await OrganizationalUnit.lockRow(ouID, on: db) else {
                throw Abort(.notFound, reason: "Folder not found")
            }
            try await ResourceBindingCleanup.revokeBindings(forDeletedFolder: ou, on: db)
            try await ou.delete(on: db)
        }
        return .noContent
    }

    // MARK: - Hierarchy Operations

    func getTree(req: Request) async throws -> OrganizationalUnitTreeResponse {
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
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or folder ID")
        let ouID = try req.requireUUIDParameter("ouID", reason: "Invalid organization or folder ID")

        let moveRequest = try req.content.decode(MoveOrganizationalUnitRequest.self)

        let ou = try await Self.requireFolder(
            ouID, organizationID: organizationID, allowing: "folder:update", on: req)

        // Moving a folder under a parent places it there, so the destination is
        // asked the same question a create under it would be.
        let destination = try await Self.requireCreate(
            in: moveRequest.newParentOuId, organizationID: organizationID, on: req)

        // A folder inherits grants and guardrails from every place above it. A
        // role on the folder alone is therefore not enough to take it out: its
        // admin could move it out from under a guardrail set above them. The
        // same goes for each place it won't be below any longer.
        let source = Self.node(ou.$parentOU.id, organizationID: organizationID)
        let route = FolderTreeService.Route(
            from: try await IAMResourceTree.ancestors(of: source, on: req.db),
            to: try await IAMResourceTree.ancestors(of: destination, on: req.db))
        for place in Set(route.left).union([source]) {
            try await OrganizationAccessService.requireFolderAction("folder:update", on: place, req: req)
        }

        let labels = try await req.requireLabelLocksAllowMove(
            of: IAMNode(type: .organizationalUnit, id: ouID), from: route.from, to: route.to)

        let moved = try await FolderTreeService.move(
            folderID: ouID, organizationID: organizationID, under: moveRequest.newParentOuId, checked: route,
            labels: labels, on: req.db)

        // Get counts for response
        let childOuCount = try await OrganizationalUnit.query(on: req.db)
            .filter(\.$parentOU.$id, .equal, ouID)
            .count()

        let projectCount = try await Project.query(on: req.db)
            .filter(\.$organizationalUnit.$id, .equal, ouID)
            .count()

        return OrganizationalUnitResponse(
            from: moved,
            childOuCount: Int(childOuCount),
            projectCount: Int(projectCount)
        )
    }

    func indexSubOUs(req: Request) async throws -> [OrganizationalUnitResponse] {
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
            .filter(req.metadataFilters())
            .sort(\.$name)
            .all()

        return try await Self.responses(for: try await Self.readable(subOUs, on: req), on: req.db)
    }

    func createSubOU(req: Request) async throws -> OrganizationalUnitResponse {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or folder ID")
        let parentOUID = try req.requireUUIDParameter("ouID", reason: "Invalid organization or folder ID")

        let createRequest = try req.content.decodeValidated(CreateOrganizationalUnitRequest.self)

        let container = try await Self.requireCreate(in: parentOUID, organizationID: organizationID, on: req)
        let labels = try await req.authorizedInitialLabels(
            createRequest.labels, in: container, creatingWith: "folder:create")

        let ou = try await FolderTreeService.create(
            name: createRequest.name, description: createRequest.description,
            labels: labels, annotations: createRequest.annotations ?? [:],
            organizationID: organizationID, parentID: parentOUID,
            actor: req.requireMutationActor(), on: req.db)
        return OrganizationalUnitResponse(from: ou, childOuCount: 0, projectCount: 0)
    }

    // MARK: - Helper Methods

    /// The place a folder sits in: another folder, or the organization itself.
    private static func node(_ folderID: UUID?, organizationID: UUID) -> IAMNode {
        folderID.map { IAMNode(type: .organizationalUnit, id: $0) }
            ?? IAMNode(type: .organization, id: organizationID)
    }

    /// The folder to change, once the caller is known to hold `action` on it.
    ///
    /// A role on the folder is enough; none is needed on the organization. A
    /// caller from outside the organization hears nothing about which folder
    /// ids exist, or where.
    private static func requireFolder(
        _ folderID: UUID, organizationID: UUID, allowing action: String, on req: Request
    ) async throws -> OrganizationalUnit {
        let folder = try await OrganizationalUnit.find(folderID, on: req.db)
        guard let folder, folder.$organization.id == organizationID else {
            try await OrganizationAccessService.requireMember(organizationID: organizationID, on: req)
            guard folder == nil else {
                throw Abort(.badRequest, reason: "Folder does not belong to the specified organization")
            }
            throw Abort(.notFound, reason: "Folder not found")
        }
        try await OrganizationAccessService.requireFolderAction(
            action, on: IAMNode(type: .organizationalUnit, id: folderID), req: req)
        return folder
    }

    /// Requires `folder:create` on the place a folder is about to go: the
    /// parent folder, or the organization for the top level.
    private static func requireCreate(
        in parentID: UUID?, organizationID: UUID, on req: Request
    ) async throws -> IAMNode {
        let place = node(parentID, organizationID: organizationID)
        if let parentID {
            let parent = try await OrganizationalUnit.find(parentID, on: req.db)
            guard let parent, parent.$organization.id == organizationID else {
                try await OrganizationAccessService.requireMember(organizationID: organizationID, on: req)
                guard parent == nil else {
                    throw Abort(.badRequest, reason: "Parent folder must belong to the same organization")
                }
                throw Abort(.badRequest, reason: "Parent folder not found")
            }
        }
        try await OrganizationAccessService.requireFolderAction("folder:create", on: place, req: req)
        return place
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
