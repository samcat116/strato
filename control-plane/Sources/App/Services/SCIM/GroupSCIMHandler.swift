import Fluent
import SQLKit
import Vapor
import SwiftSCIM

/// Fluent's database handle predates checked sendability. It is immutable here;
/// every mutable model is created or reloaded inside one method and never sent
/// to a child task or retained by the handler.
struct GroupSCIMHandler: SCIMResourceHandler, Sendable {
    typealias Resource = SCIMGroup

    static let endpoint = "Groups"
    static let schemaURI = "urn:ietf:params:scim:schemas:core:2.0:Group"

    let db: Database
    let organizationID: UUID

    // MARK: - Create

    func create(_ resource: SCIMGroup, context: SCIMRequestContext) async throws -> SCIMGroup {
        // Check for existing group with same name in this organization
        if let _ = try await App.Group.query(on: db)
            .filter(\.$name == resource.displayName)
            .filter(\.$organization.$id == organizationID)
            .first()
        {
            throw SCIMServerError.conflict(
                detail: "Group with name '\(resource.displayName)' already exists in this organization")
        }

        // Create group
        let group = App.Group(
            name: resource.displayName,
            description: "",  // SCIM Groups don't have a description field
            organizationID: organizationID,
            scimProvisioned: true
        )
        let groupID = try await db.transaction { transaction in
            try await save(group, on: transaction)
            let groupID = try group.requireID()
            try await addMembers(memberIDs(of: resource), to: groupID, on: transaction)
            return groupID
        }
        try await store(externalID: resource.externalId, of: groupID)

        return try await groupToSCIMGroup(group, context: context)
    }

    // MARK: - Get

    func get(id: String, context: SCIMRequestContext) async throws -> SCIMGroup {
        guard let uuid = UUID(uuidString: id) else {
            throw SCIMServerError.notFound(resourceType: "Group", id: id)
        }

        guard
            let group = try await App.Group.query(on: db)
                .filter(\.$id == uuid)
                .filter(\.$organization.$id == organizationID)
                .first()
        else {
            throw SCIMServerError.notFound(resourceType: "Group", id: id)
        }

        return try await groupToSCIMGroup(group, context: context)
    }

    // MARK: - Replace

    func replace(id: String, with resource: SCIMGroup, context: SCIMRequestContext) async throws -> SCIMGroup {
        // In one step, because a replacement that fails halfway would leave the
        // group without members and take away what they may do.
        let group = try await db.transaction { transaction in
            let group = try await lockGroup(id: id, on: transaction)
            try await adopt(group, on: transaction)
            try await rename(group, to: resource.displayName, on: transaction)
            try await save(group, on: transaction)
            try await replaceMembers(of: group.requireID(), with: memberIDs(of: resource), on: transaction)
            return group
        }
        try await store(externalID: resource.externalId, of: group.requireID())
        return try await groupToSCIMGroup(group, context: context)
    }

    // MARK: - Delete

    func delete(id: String, context: SCIMRequestContext) async throws {
        guard let uuid = UUID(uuidString: id) else {
            throw SCIMServerError.notFound(resourceType: "Group", id: id)
        }

        guard
            let group = try await App.Group.query(on: db)
                .filter(\.$id == uuid)
                .filter(\.$organization.$id == organizationID)
                .first()
        else {
            throw SCIMServerError.notFound(resourceType: "Group", id: id)
        }

        // Mirror rows cascade with the group row; role bindings have no FK by
        // design and are swept by principal — across every org, since a group
        // may hold cross-org bindings (issue #485).
        try await db.transaction { transaction in
            try await RoleBindingService.revokeAll(principalType: .group, principalID: uuid, on: transaction)
            try await group.delete(on: transaction)
        }

        // Delete external ID mapping
        try await SCIMExternalID.deleteMapping(
            internalId: uuid,
            resourceType: .group,
            organizationID: organizationID,
            on: db
        )
    }

    // MARK: - Search

    func search(query: SCIMServerQuery, context: SCIMRequestContext) async throws -> SCIMListResponse<SCIMGroup> {
        var groupQuery = App.Group.query(on: db)
            .filter(\.$organization.$id == organizationID)

        // Apply filter if present
        if let filter = query.filter {
            groupQuery = try applyFilter(filter, to: groupQuery)
        }

        // Get total count before pagination
        let totalCount = try await groupQuery.count()

        // Apply pagination
        let groups =
            try await groupQuery
            .sort(\.$createdAt)
            .sort(\.$id)
            .offset(query.offset)
            .limit(query.count)
            .all()

        // Convert to SCIM resources
        var scimGroups: [SCIMGroup] = []
        for group in groups {
            let scimGroup = try await groupToSCIMGroup(group, context: context)
            scimGroups.append(scimGroup)
        }

        return SCIMListResponse(
            totalResults: totalCount,
            resources: scimGroups,
            startIndex: query.startIndex,
            itemsPerPage: scimGroups.count
        )
    }

    // MARK: - Patch (override default implementation for member updates)

    func patch(id: String, operations: [SCIMPatchOperation], context: SCIMRequestContext) async throws -> SCIMGroup {
        // All operations or none (RFC 7644, section 3.5.2).
        let (group, externalID) = try await db.transaction { transaction in
            let group = try await lockGroup(id: id, on: transaction)
            try await adopt(group, on: transaction)
            var externalID: String?
            for operation in operations {
                try await applyPatchOperation(operation, to: group, externalID: &externalID, on: transaction)
            }
            try await save(group, on: transaction)
            return (group, externalID)
        }
        try await store(externalID: externalID, of: group.requireID())
        return try await groupToSCIMGroup(group, context: context)
    }

    // MARK: - Helpers

    private func groupToSCIMGroup(_ group: App.Group, context: SCIMRequestContext) async throws -> SCIMGroup {
        guard let groupID = group.id else {
            throw SCIMServerError.internalError(detail: "Group has no ID")
        }

        let location = context.resourceLocation(endpoint: Self.endpoint, id: groupID.uuidString)

        // Get external ID if exists
        let externalId = try await SCIMExternalID.findExternalID(
            internalId: groupID,
            resourceType: .group,
            organizationID: organizationID,
            on: db
        )

        // Get group members
        let memberships = try await App.UserGroup.query(on: db)
            .filter(\.$group.$id == groupID)
            .with(\.$user)
            .all()

        let members: [GroupMember]? =
            memberships.isEmpty
            ? nil
            : memberships.map { membership in
                GroupMember(
                    value: membership.$user.id.uuidString,
                    ref: context.resourceLocation(endpoint: "Users", id: membership.$user.id.uuidString),
                    display: membership.user.displayName,
                    type: "User"
                )
            }

        let meta = SCIMResourceMeta(
            resourceType: "Group",
            created: group.createdAt,
            lastModified: group.updatedAt,
            location: location,
            version: group.updatedAt.map { "W/\"\($0.timeIntervalSince1970)\"" }
        )

        return SCIMGroup(
            id: groupID.uuidString,
            externalId: externalId,
            meta: meta,
            displayName: group.name,
            members: members
        )
    }

    /// Finds the group, and has other changes to it wait until this one is done.
    private func lockGroup(id: String, on transaction: any Database) async throws -> App.Group {
        guard let uuid = UUID(uuidString: id) else {
            throw SCIMServerError.notFound(resourceType: "Group", id: id)
        }
        try await sql(transaction).raw("SELECT id FROM groups WHERE id = \(bind: uuid) FOR UPDATE").run()
        guard
            let group = try await App.Group.query(on: transaction)
                .filter(\.$id == uuid)
                .filter(\.$organization.$id == organizationID)
                .first()
        else {
            throw SCIMServerError.notFound(resourceType: "Group", id: id)
        }
        return group
    }

    /// From the first change on, the identity provider decides who is in a group,
    /// also in one that somebody made here (#2003).
    private func adopt(_ group: App.Group, on transaction: any Database) async throws {
        guard !group.scimProvisioned else { return }
        guard try await !GroupManager.hasMachines(group.requireID(), on: transaction) else {
            throw SCIMServerError.conflict(
                detail:
                    "The group '\(group.name)' has machines in it. Only people can be in a synced group, so remove the machines first"
            )
        }
        group.scimProvisioned = true
    }

    private func save(_ group: App.Group, on transaction: any Database) async throws {
        do {
            try await group.save(on: transaction)
        } catch  where DatabaseTransactionFailure.uniqueConstraint(error) != nil {
            throw SCIMServerError.conflict(
                detail: "Group with name '\(group.name)' already exists in this organization")
        }
    }

    private func rename(_ group: App.Group, to name: String, on transaction: any Database) async throws {
        guard group.name != name else { return }
        let isTaken =
            try await App.Group.query(on: transaction)
            .filter(\.$name == name)
            .filter(\.$organization.$id == organizationID)
            .filter(\.$id != group.requireID())
            .first() != nil
        guard !isTaken else {
            throw SCIMServerError.conflict(detail: "Group with name '\(name)' already exists in this organization")
        }
        group.name = name
    }

    /// Outside of the transaction that changes the group: it recovers from another
    /// request that stores the same mapping, which it can't do inside of one.
    private func store(externalID: String?, of groupID: UUID) async throws {
        guard let externalID else { return }
        try await SCIMExternalID.upsert(
            organizationID: organizationID, resourceType: .group, externalId: externalID, internalId: groupID, on: db)
    }

    private func memberIDs(of resource: SCIMGroup) -> [UUID] {
        (resource.members ?? []).compactMap { $0.value.flatMap(UUID.init(uuidString:)) }
    }

    /// Adds those who belong to the organization, and returns them.
    @discardableResult
    private func addMembers(
        _ userIDs: [UUID], to groupID: UUID, on transaction: any Database
    ) async throws -> Set<UUID> {
        guard !userIDs.isEmpty else { return [] }
        let eligible = try await UserOrganization.keepMembers(userIDs, of: organizationID, on: transaction)
        let others = Set(userIDs).subtracting(eligible)
        if !others.isEmpty {
            transaction.logger.warning(
                "SCIM group members skipped because they are not in the organization",
                metadata: [
                    "groupId": .string(groupID.uuidString), "organizationId": .string(organizationID.uuidString),
                    "userIds": .array(others.map { .string($0.uuidString) }),
                ])
        }
        for userID in eligible {
            try await App.UserGroup.add(userID: userID, toGroup: groupID, source: .scim, on: transaction)
        }
        return eligible
    }

    private func replaceMembers(
        of groupID: UUID, with userIDs: [UUID], on transaction: any Database
    ) async throws {
        let staying = try await addMembers(userIDs, to: groupID, on: transaction)
        let leaving = App.UserGroup.query(on: transaction).filter(\.$group.$id == groupID)
        if !staying.isEmpty { leaving.filter(\.$user.$id !~ Array(staying)) }
        try await leaving.delete()
    }

    private func removeMembers(_ userIDs: [UUID], from groupID: UUID, on transaction: any Database) async throws {
        guard !userIDs.isEmpty else { return }
        try await App.UserGroup.query(on: transaction)
            .filter(\.$group.$id == groupID)
            .filter(\.$user.$id ~~ userIDs)
            .delete()
    }

    private func sql(_ database: any Database) throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else {
            throw SCIMServerError.internalError(detail: "SCIM groups require an SQL database")
        }
        return sql
    }

    /// - Parameter externalID: Set when the operation gives the group a new one.
    private func applyPatchOperation(
        _ operation: SCIMPatchOperation, to group: App.Group, externalID: inout String?,
        on transaction: any Database
    ) async throws {
        guard let path = operation.path else {
            // Without a path, the value holds the attributes to change.
            guard operation.op != .remove, case .object(let attributes)? = operation.value else { return }
            for (name, value) in attributes {
                try await applyPatchOperation(
                    SCIMPatchOperation(op: operation.op, path: name, value: value), to: group,
                    externalID: &externalID, on: transaction)
            }
            return
        }

        let groupID = try group.requireID()
        let attribute = SCIMQueryFilter.attributeName(path, schema: Self.schemaURI)
        switch attribute {
        case "displayname":
            // It can't be removed.
            guard operation.op != .remove, case .string(let name)? = operation.value else { return }
            try await rename(group, to: name, on: transaction)

        case "externalid":
            guard operation.op != .remove, case .string(let value)? = operation.value else { return }
            externalID = value

        case "members":
            let userIDs = operation.value.map(extractMemberIDs)
            switch operation.op {
            case .add:
                try await addMembers(userIDs ?? [], to: groupID, on: transaction)
            case .remove:
                if let userIDs {
                    try await removeMembers(userIDs, from: groupID, on: transaction)
                } else {
                    try await replaceMembers(of: groupID, with: [], on: transaction)
                }
            case .replace:
                try await replaceMembers(of: groupID, with: userIDs ?? [], on: transaction)
            }

        default:
            // A single member: members[value eq "uuid"]
            if operation.op == .remove, attribute.hasPrefix("members["),
                let start = attribute.range(of: "value eq \""),
                let end = attribute.range(of: "\"", range: start.upperBound..<attribute.endIndex),
                let userID = UUID(uuidString: String(attribute[start.upperBound..<end.lowerBound]))
            {
                try await removeMembers([userID], from: groupID, on: transaction)
            }
        }
    }

    private func extractMemberIDs(from value: SCIMPatchValue) -> [UUID] {
        var memberIDs: [UUID] = []

        switch value {
        case .array(let items):
            for item in items {
                if case .object(let dict) = item,
                    let valueField = dict["value"],
                    case .string(let idString) = valueField,
                    let uuid = UUID(uuidString: idString)
                {
                    memberIDs.append(uuid)
                }
            }
        case .object(let dict):
            if let valueField = dict["value"],
                case .string(let idString) = valueField,
                let uuid = UUID(uuidString: idString)
            {
                memberIDs.append(uuid)
            }
        default:
            break
        }

        return memberIDs
    }

    private func applyFilter(_ filter: SCIMFilterExpression, to query: QueryBuilder<App.Group>) throws -> QueryBuilder<
        App.Group
    > {
        try SCIMQueryFilter.apply(
            filter, to: query,
            attribute: { path, op, value, query in
                try applyAttributeFilter(path: path, op: op, value: value, to: query)
            },
            present: { path, query in
                switch SCIMQueryFilter.attributeName(path, schema: Self.schemaURI) {
                case "id", "displayname":
                    // Every group has them.
                    return query
                case "externalid":
                    return try SCIMQueryFilter.externalID(
                        op: .present, value: nil, of: .group, in: organizationID, to: query)
                default:
                    throw SCIMQueryFilter.unsupported(attribute: path)
                }
            })
    }

    private func applyAttributeFilter(
        path: String,
        op: SCIMFilterOperator,
        value: SCIMComparisonValue,
        to query: QueryBuilder<App.Group>
    ) throws -> QueryBuilder<App.Group> {
        let text = try value.requireText(path: path)

        switch SCIMQueryFilter.attributeName(path, schema: Self.schemaURI) {
        case "id":
            return try SCIMQueryFilter.id(op: op, value: text, to: query)

        case "displayname":
            return try SCIMQueryFilter.string(
                keyPath: \App.Group.$name, column: "name", op: op, value: text, to: query)

        case "externalid":
            return try SCIMQueryFilter.externalID(
                op: op, value: text, of: .group, in: organizationID, to: query)

        case "members", "members.value":
            // Entra ID asks this way whether someone is in a group.
            guard op == .equal else { throw SCIMQueryFilter.unsupported(op) }
            let isMember: SQLQueryString = """
                EXISTS (
                    SELECT 1 FROM user_groups AS member
                    WHERE member.group_id = groups.id AND member.user_id::text = LOWER(\(bind: text))
                )
                """
            return query.filter(.custom(isMember))

        default:
            throw SCIMQueryFilter.unsupported(attribute: path)
        }
    }

}
