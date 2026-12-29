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
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")

        try await Self.requireGroupAction("group:read", organizationID: organizationID, on: req)

        // Get all groups in the organization
        let groups = try await Group.query(on: req.db)
            .filter(\.$organization.$id, .equal, organizationID)
            .sort(\.$name)
            .all()

        // One membership aggregate for the page instead of a COUNT per group.
        let memberCounts = try await UserGroup.counts(
            groupedBy: \.$group, in: groups.compactMap { $0.id }, on: req.db)

        return groups.map { group in
            GroupResponse(from: group, memberCount: group.id.flatMap { memberCounts[$0] } ?? 0)
        }
    }

    func show(req: Request) async throws -> GroupResponse {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or group ID")
        let groupID = try req.requireUUIDParameter("groupID", reason: "Invalid organization or group ID")

        try await Self.requireGroupAction("group:read", organizationID: organizationID, on: req)

        guard let group = try await Group.find(groupID, on: req.db) else {
            throw Abort(.notFound, reason: "Group not found")
        }

        // Verify group belongs to the organization
        if group.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Group does not belong to the specified organization")
        }

        let memberCount = try await group.getMemberCount(on: req.db)
        return GroupResponse(from: group, memberCount: memberCount)
    }

    func create(req: Request) async throws -> GroupResponse {
        _ = try req.auth.require(User.self)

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

        // Create group
        let group = Group(
            name: createRequest.name,
            description: createRequest.description,
            organizationID: organizationID
        )

        try await group.save(on: req.db)

        return GroupResponse(from: group, memberCount: 0)
    }

    func update(req: Request) async throws -> GroupResponse {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or group ID")
        let groupID = try req.requireUUIDParameter("groupID", reason: "Invalid organization or group ID")

        let updateRequest = try req.content.decodeValidated(UpdateGroupRequest.self)

        try await Self.requireGroupAction("group:manage", organizationID: organizationID, on: req)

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

        try await group.save(on: req.db)

        let memberCount = try await group.getMemberCount(on: req.db)
        return GroupResponse(from: group, memberCount: memberCount)
    }

    func delete(req: Request) async throws -> HTTPStatus {
        _ = try req.auth.require(User.self)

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

        // `user_groups` cascades with the group row; role bindings have no FK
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
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or group ID")
        let groupID = try req.requireUUIDParameter("groupID", reason: "Invalid organization or group ID")

        try await Self.requireGroupAction("group:read", organizationID: organizationID, on: req)

        guard let group = try await Group.find(groupID, on: req.db) else {
            throw Abort(.notFound, reason: "Group not found")
        }

        // Verify group belongs to organization
        if group.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Group does not belong to the specified organization")
        }

        return try await group.getMembersWithJoinDates(on: req.db)
    }

    func addMembers(req: Request) async throws -> HTTPStatus {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or group ID")
        let groupID = try req.requireUUIDParameter("groupID", reason: "Invalid organization or group ID")

        let addRequest = try req.content.decode(AddGroupMemberRequest.self)

        try await Self.requireGroupAction("group:manage", organizationID: organizationID, on: req)

        guard let group = try await Group.find(groupID, on: req.db) else {
            throw Abort(.notFound, reason: "Group not found")
        }

        // Verify group belongs to organization
        if group.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Group does not belong to the specified organization")
        }

        // Add each user to the group
        for userID in addRequest.userIds {
            // Verify user exists and belongs to organization
            let userOrg = try await UserOrganization.query(on: req.db)
                .filter(\.$user.$id, .equal, userID)
                .filter(\.$organization.$id, .equal, organizationID)
                .first()

            guard userOrg != nil else {
                req.logger.warning(
                    "Attempted to add user \(userID) who is not a member of organization \(organizationID)")
                continue  // Skip invalid users instead of failing the entire request
            }

            try await group.addMember(userID, on: req.db)
        }

        return .ok
    }

    func removeMembers(req: Request) async throws -> HTTPStatus {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization or group ID")
        let groupID = try req.requireUUIDParameter("groupID", reason: "Invalid organization or group ID")

        let removeRequest = try req.content.decode(RemoveGroupMemberRequest.self)

        try await Self.requireGroupAction("group:manage", organizationID: organizationID, on: req)

        guard let group = try await Group.find(groupID, on: req.db) else {
            throw Abort(.notFound, reason: "Group not found")
        }

        // Verify group belongs to organization
        if group.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Group does not belong to the specified organization")
        }

        // Remove each user from the group
        for userID in removeRequest.userIds {
            try await group.removeMember(userID, on: req.db)
        }

        return .ok
    }

    func removeMember(req: Request) async throws -> HTTPStatus {
        _ = try req.auth.require(User.self)

        let organizationID = try req.requireUUIDParameter(
            "organizationID", reason: "Invalid organization, group, or user ID")
        let groupID = try req.requireUUIDParameter("groupID", reason: "Invalid organization, group, or user ID")
        let userID = try req.requireUUIDParameter("userID", reason: "Invalid organization, group, or user ID")

        try await Self.requireGroupAction("group:manage", organizationID: organizationID, on: req)

        guard let group = try await Group.find(groupID, on: req.db) else {
            throw Abort(.notFound, reason: "Group not found")
        }

        // Verify group belongs to organization
        if group.$organization.id != organizationID {
            throw Abort(.badRequest, reason: "Group does not belong to the specified organization")
        }

        try await group.removeMember(userID, on: req.db)

        return .ok
    }

    // MARK: - Helper Methods

    /// Enforces a `group:*` action on the organization that owns the groups.
    ///
    /// Groups are not nodes in the IAM tree, so the organization is the
    /// resource every `group:*` decision is made on. These routes used to ask
    /// `org:read` and `org:update` instead, which left `group:read` and
    /// `group:manage` in the vocabulary with nothing consulting them: any
    /// member could list groups and their members' emails, and a guardrail or
    /// custom role naming either action bound nothing.
    private static func requireGroupAction(
        _ action: String, organizationID: UUID, on req: Request
    ) async throws {
        guard try await req.can(action, on: IAMNode(type: .organization, id: organizationID)) else {
            throw Abort(.forbidden, reason: "Group access required")
        }
    }
}
