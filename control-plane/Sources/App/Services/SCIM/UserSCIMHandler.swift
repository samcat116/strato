import Fluent
import Vapor
import SwiftSCIM

/// Fluent's database handle predates checked sendability. It is immutable here;
/// every mutable model is created or reloaded inside one method and never sent
/// to a child task or retained by the handler.
struct UserSCIMHandler: SCIMResourceHandler, Sendable {
    typealias Resource = SCIMUser

    static let endpoint = "Users"
    static let schemaURI = "urn:ietf:params:scim:schemas:core:2.0:User"

    let db: Database
    let organizationID: UUID

    // MARK: - Create

    func create(_ resource: SCIMUser, context: SCIMRequestContext) async throws -> SCIMUser {
        let username = try validateIdentity { try UserController.validateUsername(resource.userName) }
        // Check for existing user with same username
        if let _ = try await User.query(on: db)
            .filter(\.$username == username)
            .first()
        {
            throw SCIMServerError.conflict(detail: "User with username '\(resource.userName)' already exists")
        }

        // Extract primary email
        let email =
            resource.emails?.first(where: { $0.primary == true })?.value
            ?? resource.emails?.first?.value
            ?? "\(username)@scim.local"

        // Create user
        let user = User(
            username: username,
            email: try validateIdentity { try UserController.validateEmail(email) },
            displayName: try validateIdentity {
                try UserController.validateDisplayName(resource.displayName ?? resource.name?.formatted ?? username)
            },
            source: .scim,
            scimProvisioned: true,
            scimOrganizationID: organizationID,
            scimActive: resource.active ?? true
        )
        if try await User.query(on: db).filter(\.$email == user.email).first() != nil {
            throw SCIMServerError.conflict(detail: "Email already belongs to an account")
        }
        // Together, because an account outside of the organization is out of the
        // directory's reach, and its username stays taken.
        let userID = try await db.transaction { transaction in
            do {
                try await user.save(on: transaction)
            } catch  where DatabaseTransactionFailure.uniqueConstraint(error) != nil {
                throw SCIMServerError.conflict(detail: "An account with this username or email already exists")
            }
            let userID = try user.requireID()
            try await UserOrganization(userID: userID, organizationID: organizationID).save(on: transaction)
            return userID
        }

        // Store external ID mapping if provided
        if let externalId = resource.externalId {
            try await SCIMExternalID.upsert(
                organizationID: organizationID,
                resourceType: .user,
                externalId: externalId,
                internalId: userID,
                on: db
            )
        }

        return try await userToSCIMUser(user, context: context)
    }

    // MARK: - Get

    func get(id: String, context: SCIMRequestContext) async throws -> SCIMUser {
        guard let uuid = UUID(uuidString: id) else {
            throw SCIMServerError.notFound(resourceType: "User", id: id)
        }

        guard
            let user = try await User.query(on: db)
                .filter(\.$id == uuid)
                .first()
        else {
            throw SCIMServerError.notFound(resourceType: "User", id: id)
        }

        // Verify user is in this organization
        let isMember =
            try await UserOrganization.query(on: db)
            .filter(\.$user.$id == uuid)
            .filter(\.$organization.$id == organizationID)
            .first() != nil

        guard isMember else {
            throw SCIMServerError.notFound(resourceType: "User", id: id)
        }

        return try await userToSCIMUser(user, context: context)
    }

    /// Only the provisioning directory may change a global identity. Legacy
    /// accounts without a verified owner remain read-only until reviewed.
    private func ownedMembership(id: String) async throws -> UserOrganization {
        guard let uuid = UUID(uuidString: id),
            let membership = try await UserOrganization.query(on: db)
                .filter(\.$user.$id == uuid)
                .filter(\.$organization.$id == organizationID)
                .with(\.$user)
                .first(), try await !SystemAdmins.contains(uuid, on: db)
        else {
            throw SCIMServerError.notFound(resourceType: "User", id: id)
        }
        let user = membership.user
        if user.source == .scim, user.scimProvisioned, user.scimOrganizationID == nil {
            db.logger.warning(
                "SCIM write blocked because the provisioning organization is unverified",
                metadata: ["userId": .string(uuid.uuidString), "organizationId": .string(organizationID.uuidString)])
            throw SCIMServerError.conflict(
                detail:
                    "This account has no verified provisioning organization. An administrator must verify ownership before SCIM can modify it."
            )
        }
        guard user.isProvisionedBySCIM(in: organizationID) else {
            throw SCIMServerError.notFound(resourceType: "User", id: id)
        }
        return membership
    }

    // MARK: - Replace

    func replace(id: String, with resource: SCIMUser, context: SCIMRequestContext) async throws -> SCIMUser {
        let membership = try await ownedMembership(id: id)
        let user = membership.user
        let uuid = membership.$user.id

        // PATCH replays the stored resource through replace. Unchanged historic
        // identities must not block offboarding or become dirty model fields.
        let username =
            resource.userName == user.username
            ? user.username
            : try validateIdentity { try UserController.validateUsername(resource.userName) }
        let proposedDisplayName = resource.displayName ?? resource.name?.formatted ?? username
        let displayName =
            proposedDisplayName == user.displayName
            ? user.displayName
            : try validateIdentity { try UserController.validateDisplayName(proposedDisplayName) }
        let email = try
            (resource.emails?.first(where: { $0.primary == true })?.value
            ?? resource.emails?.first?.value).map { value in
                value == user.email
                    ? user.email
                    : try validateIdentity { try UserController.validateEmail(value) }
            }

        // Check if new username is already taken by another user
        if user.username != username {
            let existingUser = try await User.query(on: db)
                .filter(\.$username == username)
                .filter(\.$id != uuid)
                .first()
            if existingUser != nil {
                throw SCIMServerError.conflict(detail: "User with username '\(resource.userName)' already exists")
            }
        }

        // Update user fields
        if user.username != username { user.username = username }
        if user.displayName != displayName { user.displayName = displayName }
        let wasActive = user.scimActive
        user.scimActive = resource.active ?? true

        // SCIM deactivation is the IdP's offboarding/suspension signal, so it
        // must revoke access immediately — `scimActive` alone is only checked
        // at OIDC login. Mirror the SSF disable path: `disabledAt` makes
        // `UserSecurityMiddleware` and the passkey login path reject the user,
        // and the `sessionEpoch` bump invalidates existing sessions.
        if wasActive && !user.scimActive {
            if user.disabledAt == nil {
                user.disabledAt = Date()
            }
            user.sessionEpoch += 1
        } else if !wasActive && user.scimActive {
            user.disabledAt = nil
        }

        if let email, email != user.email {
            if try await User.query(on: db).filter(\.$email == email).filter(\.$id != uuid).first() != nil {
                throw SCIMServerError.conflict(detail: "Email already belongs to an account")
            }
            user.email = email
        }

        if wasActive && !user.scimActive {
            guard try await SystemAdmins.saveUnlessAdmin(user, on: db) else {
                throw SCIMServerError.notFound(resourceType: "User", id: id)
            }
        } else {
            try await user.save(on: db)
        }

        // Update external ID mapping if provided
        if let externalId = resource.externalId {
            try await SCIMExternalID.upsert(
                organizationID: organizationID,
                resourceType: .user,
                externalId: externalId,
                internalId: uuid,
                on: db
            )
        }

        return try await userToSCIMUser(user, context: context)
    }

    // MARK: - Delete

    func delete(id: String, context: SCIMRequestContext) async throws {
        let membership = try await ownedMembership(id: id)
        let user = membership.user
        let uuid = membership.$user.id

        // Soft delete - set scimActive to false, and revoke access immediately
        // (mirrors the SSF disable path): `disabledAt` makes the security
        // middleware and passkey login reject the user, and the epoch bump
        // invalidates existing sessions.
        user.scimActive = false
        if user.disabledAt == nil {
            user.disabledAt = Date()
        }
        user.sessionEpoch += 1
        guard try await SystemAdmins.saveUnlessAdmin(user, on: db) else {
            throw SCIMServerError.notFound(resourceType: "User", id: id)
        }

        // Remove the organization membership and everything held inside the
        // org — group memberships and role bindings
        // across the org's whole subtree (issue #485). Bindings the user
        // holds in other orgs are those orgs' grants and stay.
        try await db.transaction { transaction in
            try await membership.delete(on: transaction)
            try await OffboardingSweep.userLeftOrganization(
                userID: uuid, organizationID: organizationID, on: transaction)
        }

        // Delete external ID mapping
        try await SCIMExternalID.deleteMapping(
            internalId: uuid,
            resourceType: .user,
            organizationID: organizationID,
            on: db
        )
    }

    // MARK: - Search

    func search(query: SCIMServerQuery, context: SCIMRequestContext) async throws -> SCIMListResponse<SCIMUser> {
        // Get all users in this organization
        var userQuery = User.query(on: db)
            .join(UserOrganization.self, on: \User.$id == \UserOrganization.$user.$id)
            .filter(UserOrganization.self, \.$organization.$id == organizationID)

        // Apply filter if present
        if let filter = query.filter {
            userQuery = try applyFilter(filter, to: userQuery)
        }

        // Get total count before pagination
        let totalCount = try await userQuery.count()

        // Apply pagination
        let users =
            try await userQuery
            .sort(\.$createdAt)
            .sort(\.$id)
            .offset(query.offset)
            .limit(query.count)
            .all()

        // Convert to SCIM resources
        var scimUsers: [SCIMUser] = []
        for user in users {
            let scimUser = try await userToSCIMUser(user, context: context)
            scimUsers.append(scimUser)
        }

        return SCIMListResponse(
            totalResults: totalCount,
            resources: scimUsers,
            startIndex: query.startIndex,
            itemsPerPage: scimUsers.count
        )
    }

    // MARK: - Helpers

    private func validateIdentity(_ validate: () throws -> String) throws -> String {
        do { return try validate() } catch let error as Abort {
            throw SCIMServerError.badRequest(detail: error.reason, scimType: .invalidValue)
        }
    }

    private func userToSCIMUser(_ user: User, context: SCIMRequestContext) async throws -> SCIMUser {
        guard let userID = user.id else {
            throw SCIMServerError.internalError(detail: "User has no ID")
        }

        let location = context.resourceLocation(endpoint: Self.endpoint, id: userID.uuidString)

        // Get external ID if exists
        let externalId = try await SCIMExternalID.findExternalID(
            internalId: userID,
            resourceType: .user,
            organizationID: organizationID,
            on: db
        )

        // Note: Groups field is omitted from user responses to avoid Swift type naming
        // conflicts between App.UserGroup and SwiftSCIM.UserGroup. IdPs typically
        // track group membership through the Groups endpoint, not the Users endpoint.

        let meta = SCIMResourceMeta(
            resourceType: "User",
            created: user.createdAt,
            lastModified: user.updatedAt,
            location: location,
            version: user.updatedAt.map { "W/\"\($0.timeIntervalSince1970)\"" }
        )

        return SCIMUser(
            id: userID.uuidString,
            externalId: externalId,
            meta: meta,
            userName: user.username,
            name: UserName(formatted: user.displayName),
            displayName: user.displayName,
            active: user.scimActive,
            emails: [
                SCIMMultiValuedAttribute(
                    value: user.email,
                    type: "work",
                    primary: true
                )
            ]
        )
    }

    private func applyFilter(_ filter: SCIMFilterExpression, to query: QueryBuilder<User>) throws -> QueryBuilder<User>
    {
        try SCIMQueryFilter.apply(
            filter, to: query,
            attribute: { path, op, value, query in
                try applyAttributeFilter(path: path, op: op, value: value, to: query)
            },
            present: { path, query in
                switch SCIMQueryFilter.attributeName(path, schema: Self.schemaURI) {
                case "id", "username", "displayname", "emails", "emails.value", "active":
                    // Every account has them.
                    return query
                case "externalid":
                    return try SCIMQueryFilter.externalID(
                        op: .present, value: nil, of: .user, in: organizationID, to: query)
                default:
                    throw SCIMQueryFilter.unsupported(attribute: path)
                }
            })
    }

    private func applyAttributeFilter(
        path: String,
        op: SCIMFilterOperator,
        value: SCIMComparisonValue,
        to query: QueryBuilder<User>
    ) throws -> QueryBuilder<User> {
        let text = try value.requireText(path: path)

        switch SCIMQueryFilter.attributeName(path, schema: Self.schemaURI) {
        case "id":
            return try SCIMQueryFilter.id(op: op, value: text, to: query)

        case "username":
            return try SCIMQueryFilter.string(
                keyPath: \User.$username, column: "username", op: op, value: text, to: query)

        case "displayname":
            return try SCIMQueryFilter.string(
                keyPath: \User.$displayName, column: "display_name", op: op, value: text, to: query)

        case "emails", "emails.value", "emails[type eq \"work\"].value":
            return try SCIMQueryFilter.string(
                keyPath: \User.$email, column: "email", op: op, value: text, to: query)

        case "active":
            guard let isActive = Bool(text.lowercased()) else {
                throw SCIMServerError.invalidFilter(detail: "SCIM filter on 'active' needs true or false")
            }
            switch op {
            case .equal: return query.filter(\.$scimActive == isActive)
            case .notEqual: return query.filter(\.$scimActive != isActive)
            default: throw SCIMQueryFilter.unsupported(op)
            }

        case "externalid":
            return try SCIMQueryFilter.externalID(
                op: op, value: text, of: .user, in: organizationID, to: query)

        default:
            throw SCIMQueryFilter.unsupported(attribute: path)
        }
    }

}
