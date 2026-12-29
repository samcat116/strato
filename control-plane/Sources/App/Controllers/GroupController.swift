import Foundation
import StratoAPITypes
import Vapor
import Fluent

struct GroupController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let organizations = routes.grouped("api", "organizations")

        // Group routes under organization context
        organizations.group(":organizationID") { org in
            let groups = org.grouped("groups")
            groups.get(use: index)
            groups.post(use: create)

            groups.group(":groupID") { group in
                group.get(use: show)
                group.put(use: update)
                group.delete(use: delete)
                group.get("members", use: getMembers)
                group.post("members", use: addMembers)
                group.delete("members", use: removeMembers)
                group.delete("members", ":userID", use: removeMember)
            }
        }
    }

    // MARK: - Group CRUD Operations

    func index(req: Request) async throws -> [GroupResponse] {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        try await Self.requireGroupAction("group:read", organizationID: organizationID, on: req)

        // Get all groups in the organization
        let groups = try await Group.query(on: req.db)
            .filter(\.$organization.$id, .equal, organizationID)
            .filter(req.metadataFilters())
            .sort(\.$name)
            .all()

        // One membership aggregate for the page instead of a COUNT per group.
        let memberCounts = try await UserGroup.counts(
            groupedBy: \.$group, in: groups.compactMap { $0.id }, on: req.db)
        let machineCounts = try await GroupMachine.counts(
            groupedBy: \.$group, in: groups.compactMap { $0.id }, on: req.db)

        let managers = try await GroupManager.of(Set(groups.compactMap(\.id)), on: req.db)

        return groups.map { group in
            GroupResponse(
                from: group, memberCount: group.id.flatMap { memberCounts[$0] } ?? 0,
                machineCount: group.id.flatMap { machineCounts[$0] } ?? 0,
                managedBy: group.id.flatMap { managers[$0] })
        }
    }

    func show(req: Request) async throws -> GroupResponse {
        try await Self.response(Self.group("group:read", on: req), on: req.db)
    }

    func create(req: Request) async throws -> GroupResponse {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        let createRequest = try req.content.decodeValidated(CreateGroupRequest.self)

        try await Self.requireGroupAction("group:manage", organizationID: organizationID, on: req)

        // Check for name uniqueness within organization
        let existingGroup = try await Group.query(on: req.db)
            .filter(\.$organization.$id, .equal, organizationID)
            .filter(\.$name, .equal, createRequest.name)
            .first()

        if existingGroup != nil {
            throw Abort(.conflict, reason: "Group name already exists in this organization")
        }

        let labels = try await req.authorizedInitialLabels(
            createRequest.labels, in: IAMNode(type: .organization, id: organizationID), creatingWith: "group:manage",
            acceptingOwn: false)
        let group = Group(
            name: createRequest.name,
            description: createRequest.description,
            organizationID: organizationID,
            annotations: createRequest.annotations ?? [:]
        )

        try await group.save(labelsBy: req.requireMutationActor(), authorized: labels, on: req.db)

        return GroupResponse(from: group, memberCount: 0, machineCount: 0)
    }

    func update(req: Request) async throws -> GroupResponse {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or group ID")
        let groupID = try req.requireUUIDParameter("groupID", reason: "Invalid organization or group ID")

        let updateRequest = try req.content.decodeValidated(UpdateGroupRequest.self)

        // Whoever manages labels doesn't have to manage groups to change just those.
        let onlyLabels =
            updateRequest.labels != nil && updateRequest.name == nil && updateRequest.description == nil
            && updateRequest.annotations == nil
        try await Self.requireGroupAction(
            onlyLabels ? IAMRoleRegistry.labelAction : "group:manage", organizationID: organizationID, on: req)

        guard let group = try await Group.find(groupID, on: req.db) else {
            throw Abort(.notFound, reason: "Group not found")
        }

        // Verify group belongs to organization
        if group.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Group does not belong to the specified organization")
        }

        // Update fields
        if let name = updateRequest.name {
            // Check name uniqueness
            let existingGroup = try await Group.query(on: req.db)
                .filter(\.$organization.$id, .equal, organizationID)
                .filter(\.$name, .equal, name)
                .filter(\.$id, .notEqual, groupID)
                .first()

            if existingGroup != nil {
                throw Abort(.conflict, reason: "Group name already exists in this organization")
            }

            group.name = name
        }

        if let description = updateRequest.description {
            group.description = description
        }

        // A sync may rename the group, but never touches its labels.
        let labels = try await req.authorizedMetadataChange(
            updateRequest.labels, annotations: updateRequest.annotations, to: group,
            at: IAMNode(type: .organization, id: organizationID))
        try await group.save(labelsBy: req.requireMutationActor(), authorized: labels, on: req.db)

        return try await Self.response(group, on: req.db)
    }

    func delete(req: Request) async throws -> HTTPStatus {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or group ID")
        let groupID = try req.requireUUIDParameter("groupID", reason: "Invalid organization or group ID")

        try await Self.requireGroupAction("group:manage", organizationID: organizationID, on: req)

        guard let group = try await Group.find(groupID, on: req.db) else {
            throw Abort(.notFound, reason: "Group not found")
        }

        // Verify group belongs to organization
        if group.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Group does not belong to the specified organization")
        }

        // The members cascade with the group row; role bindings have no FK
        // by design and must be swept by
        // principal — across every org, since a group may hold cross-org
        // bindings (issue #485).
        try await req.db.transaction { db in
            // A grant to the group at the same time has to end first.
            guard try await Group.lockRow(groupID, on: db) else { throw Abort(.notFound, reason: "Group not found") }
            try await RoleBindingService.revokeAll(principalType: .group, principalID: groupID, on: db)
            try await group.delete(on: db)
        }
        return .noContent
    }

    // MARK: - Group Membership Operations

    func getMembers(req: Request) async throws -> [GroupMemberResponse] {
        try await Self.group("group:read", on: req).getMembersWithJoinDates(on: req.db)
    }

    func addMembers(req: Request) async throws -> HTTPStatus {
        let userIDs = try req.content.decode(AddGroupMemberRequest.self).userIds
        let group = try await Self.group("group:manage", on: req)
        let organizationID = group.$organization.id
        try await Self.withMembers(of: group, on: req.db) { manager, db in
            try await manager?.requireAddable(userIDs, on: db)
            let members = try await UserOrganization.keepMembers(userIDs, of: organizationID, on: db)
            // Skipped, instead of failing the entire request.
            for userID in Set(userIDs).subtracting(members) {
                req.logger.warning(
                    "Attempted to add user \(userID) who is not a member of organization \(organizationID)")
            }
            for userID in members.sorted(by: { $0.uuidString < $1.uuidString }) {
                try await group.addMember(userID, on: db)
            }
        }
        return .ok
    }

    func removeMembers(req: Request) async throws -> HTTPStatus {
        let userIDs = try req.content.decode(RemoveGroupMemberRequest.self).userIds
        return try await remove(userIDs, on: req)
    }

    func removeMember(req: Request) async throws -> HTTPStatus {
        let userID = try req.requireUUIDParameter("userID", reason: "Invalid organization, group, or user ID")
        return try await remove([userID], on: req)
    }

    private func remove(_ userIDs: [UUID], on req: Request) async throws -> HTTPStatus {
        let group = try await Self.group("group:manage", on: req)
        let groupID = try group.requireID()
        try await Self.withMembers(of: group, on: req.db) { manager, db in
            try await manager?.requireRemovable(userIDs, from: groupID, on: db)
            try await UserGroup.query(on: db)
                .filter(\.$group.$id == groupID).filter(\.$user.$id ~~ userIDs).delete()
        }
        return .ok
    }

    /// Changes who is in the group in one step, while neither a sync nor a provider
    /// that starts to fill the group comes in between.
    private static func withMembers(
        of group: Group, on db: any Database,
        _ change: @escaping @Sendable (GroupManager?, any Database) async throws -> Void
    ) async throws {
        let groupID = try group.requireID()
        try await db.transaction { db in
            guard try await Group.lockRow(groupID, on: db) else { throw Abort(.notFound, reason: "Group not found") }
            try await change(GroupManager.of([groupID], on: db)[groupID], db)
        }
    }

    // MARK: - Helper Methods

    private static func response(_ group: Group, on db: any Database) async throws -> GroupResponse {
        let id = try group.requireID()
        return GroupResponse(
            from: group, memberCount: try await group.getMemberCount(on: db),
            machineCount: try await GroupMachine.query(on: db).filter(\.$group.$id == id).count(),
            managedBy: try await GroupManager.of([id], on: db)[id])
    }

    /// The group in the path, when the caller may do this to the groups of its
    /// organization.
    private static func group(_ action: String, on req: Request) async throws -> Group {
        let reason = "Invalid organization or group ID"
        let organizationID = try req.requireUUIDParameter("organizationID", reason: reason)
        let groupID = try req.requireUUIDParameter("groupID", reason: reason)
        try await requireGroupAction(action, organizationID: organizationID, on: req)
        guard let group = try await Group.find(groupID, on: req.db) else {
            throw Abort(.notFound, reason: "Group not found")
        }
        guard group.$organization.id == organizationID else {
            throw Abort(.badRequest, reason: "Group does not belong to the specified organization")
        }
        return group
    }

    /// Enforces a `group:*` action on the organization that owns the groups.
    ///
    /// Groups are not nodes in the IAM tree, so the organization is the
    /// resource every `group:*` decision is made on. These routes used to ask
    /// `org:read` and `org:update` instead, which left `group:read` and
    /// `group:manage` in the vocabulary with nothing consulting them: any
    /// member could list groups and their members' emails, and a guardrail or
    /// custom role naming either action bound nothing.
    static func requireGroupAction(
        _ action: String, organizationID: UUID, on req: Request
    ) async throws {
        try await req.authorize(action, on: IAMNode(type: .organization, id: organizationID), "Group access required")
    }
}
