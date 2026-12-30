import Fluent
import SQLKit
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
        let address = primaryEmail(of: resource)

        let user = User(
            username: username,
            email: try validateIdentity {
                try UserController.validateEmail(address?.value ?? "\(username)@scim.local")
            },
            displayName: try validateIdentity {
                try UserController.validateDisplayName(
                    resource.displayName ?? SCIMProfile.derivedDisplayName(name: resource.name, username: username))
            },
            source: .scim,
            scimProvisioned: true,
            scimOrganizationID: organizationID,
            scimActive: resource.active ?? true
        )
        user.scimProfile = try profile(of: resource, displayName: user.displayName, emailType: address?.type)

        // Together, because an account outside of the organization is out of the
        // directory's reach, and its username stays taken.
        return try await db.transaction { transaction in
            try await SCIMExternalID.lock(organizationID: organizationID, on: transaction)
            try await SystemAdmins.lock(on: transaction)
            try await freeIdentity(username: user.username, email: user.email, for: nil, on: transaction)
            try await save(user, on: transaction)
            let userID = try user.requireID()
            try await UserOrganization(userID: userID, organizationID: organizationID).save(on: transaction)
            if let externalID = resource.externalId {
                try await SCIMExternalID.upsert(
                    organizationID: organizationID, resourceType: .user, externalId: externalID,
                    internalId: userID, on: transaction)
            }
            return try await userToSCIMUser(user, context: context, on: transaction)
        }
    }

    /// Makes sure that nobody else has this username or email address.
    ///
    /// Someone whom this directory removed gives theirs up, so that a person who left
    /// can be added again, or their name go to someone else. The new account is a new
    /// one: passkeys, API keys and memberships elsewhere stay with the old account,
    /// which nobody can sign in to. It also gives up its link to a sign-in provider,
    /// or the person would keep arriving there.
    private func freeIdentity(
        username: String, email: String, for userID: UUID?, on transaction: any Database
    ) async throws {
        try await transaction.requireSQL().raw(
            "SELECT id FROM users WHERE username = \(bind: username) OR email = \(bind: email) ORDER BY id FOR UPDATE"
        ).run()
        let holders = try await User.query(on: transaction)
            .group(.or) { $0.filter(\.$username == username).filter(\.$email == email) }
            .all()
        for holder in holders where holder.id != userID {
            guard try await isRemoved(holder, on: transaction) else {
                throw SCIMServerError.conflict(
                    detail: holder.username == username
                        ? "User with username '\(username)' already exists"
                        : "Email already belongs to an account")
            }
            let id = try holder.requireID().uuidString.lowercased()
            holder.username = "removed-\(id)"
            holder.email = "\(id)@removed.invalid"
            holder.$oidcProvider.id = nil
            holder.oidcSubject = nil
            try await holder.save(on: transaction)
            transaction.logger.info(
                "Freed the username and email address of an account that SCIM removed",
                metadata: ["userId": .string(id), "organizationId": .string(organizationID.uuidString)])
        }
    }

    /// Whether this directory made the account and switched it off, and it has left the
    /// organization. It doesn't matter who took it out: names are unique in a directory
    /// too, so one that hands this name out again has no use for the old account, which
    /// nobody can sign in to.
    private func isRemoved(_ user: User, on transaction: any Database) async throws -> Bool {
        let userID = try user.requireID()
        guard user.isProvisionedBySCIM(in: organizationID), !user.scimActive,
            try await !SystemAdmins.contains(userID, on: transaction)
        else { return false }
        return try await UserOrganization.query(on: transaction)
            .filter(\.$user.$id == userID)
            .filter(\.$organization.$id == organizationID)
            .first() == nil
    }

    private func save(_ user: User, on transaction: any Database) async throws {
        do {
            try await user.save(on: transaction)
        } catch  where DatabaseTransactionFailure.uniqueConstraint(error) != nil {
            throw SCIMServerError.conflict(detail: "An account with this username or email already exists")
        }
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

        return try await userToSCIMUser(user, context: context, on: db)
    }

    /// Only the provisioning directory may change a global identity. Legacy
    /// accounts without a verified owner remain read-only until reviewed.
    ///
    /// Has other changes to the person wait until the transaction ends.
    private func ownedMembership(id: String, on transaction: any Database) async throws -> UserOrganization {
        guard let uuid = UUID(uuidString: id) else {
            throw SCIMServerError.notFound(resourceType: "User", id: id)
        }
        try await SystemAdmins.lock(on: transaction)
        try await transaction.requireSQL().raw("SELECT id FROM users WHERE id = \(bind: uuid) FOR UPDATE").run()
        guard
            let membership = try await UserOrganization.query(on: transaction)
                .filter(\.$user.$id == uuid)
                .filter(\.$organization.$id == organizationID)
                .with(\.$user)
                .first(), try await !SystemAdmins.contains(uuid, on: transaction)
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

    // MARK: - Replace and patch

    func replace(id: String, with resource: SCIMUser, context: SCIMRequestContext) async throws -> SCIMUser {
        try await update(id: id, context: context) { _ in resource }
    }

    func patch(id: String, operations: [SCIMPatchOperation], context: SCIMRequestContext) async throws -> SCIMUser {
        try await update(id: id, removesMissingExternalID: true, context: context) { current in
            let removed = operations.filter { $0.op == .remove }.compactMap(\.path)
                .map { SCIMQueryFilter.attributeName($0, schema: Self.schemaURI) }
            // Without a username the result isn't a person at all, so this one can't wait
            // for it.
            guard !removed.contains("username") else {
                throw SCIMServerError.mutability(detail: "A person needs a username")
            }
            let patched = try SCIMPatchApplicator.apply(operations, to: current)
            guard primaryEmail(of: patched) != nil else {
                throw SCIMServerError.mutability(detail: "A person needs an email address")
            }
            guard patched.active != nil else {
                throw SCIMServerError.mutability(detail: "A person is active or not, so set 'active' instead")
            }
            return patched
        }
    }

    /// - Parameter removesMissingExternalID: Whether a person without an external ID
    ///   loses the one they have. A `PUT` may leave out what it doesn't change
    ///   (RFC 7644, section 3.5.1), and sign-in goes by this ID.
    private func update(
        id: String, removesMissingExternalID: Bool = false, context: SCIMRequestContext,
        _ change: @escaping @Sendable (SCIMUser) throws -> SCIMUser
    ) async throws -> SCIMUser {
        try await db.transaction { transaction in
            try await SCIMExternalID.lock(organizationID: organizationID, on: transaction)
            let user = try await ownedMembership(id: id, on: transaction).user
            let current = try await userToSCIMUser(user, context: context, on: transaction)
            try context.requireMatch(version: current.meta?.version)
            let resource = try change(current)
            try await apply(resource, to: user, on: transaction)
            if let externalID = resource.externalId {
                try await SCIMExternalID.upsert(
                    organizationID: organizationID, resourceType: .user, externalId: externalID,
                    internalId: user.requireID(), on: transaction)
            } else if removesMissingExternalID, current.externalId != nil {
                try await SCIMExternalID.deleteMapping(
                    internalId: user.requireID(), resourceType: .user, organizationID: organizationID,
                    on: transaction)
            }
            return try await userToSCIMUser(user, context: context, on: transaction)
        }
    }

    private func apply(_ resource: SCIMUser, to user: User, on transaction: any Database) async throws {
        // PATCH replays the stored resource. Unchanged historic identities must
        // not block offboarding or become dirty model fields.
        let username =
            resource.userName == user.username
            ? user.username
            : try validateIdentity { try UserController.validateUsername(resource.userName) }
        let proposedDisplayName =
            resource.displayName ?? SCIMProfile.derivedDisplayName(name: resource.name, username: username)
        let displayName =
            proposedDisplayName == user.displayName
            ? user.displayName
            : try validateIdentity { try UserController.validateDisplayName(proposedDisplayName) }
        let address = primaryEmail(of: resource)
        let email =
            try address.map { address in
                address.value == user.email
                    ? user.email
                    : try validateIdentity { try UserController.validateEmail(address.value) }
            } ?? user.email

        if user.username != username || user.email != email {
            try await freeIdentity(username: username, email: email, for: user.requireID(), on: transaction)
        }

        // Update user fields
        if user.username != username { user.username = username }
        if user.displayName != displayName { user.displayName = displayName }
        if user.email != email { user.email = email }
        let profile = try profile(
            of: resource, displayName: displayName,
            emailType: address == nil ? user.scimProfile?.emailType : address?.type)
        if user.scimProfile != profile { user.scimProfile = profile }

        // Whoever leaves `active` out, or removes it, doesn't switch anyone on.
        let wasActive = user.scimActive
        user.scimActive = resource.active ?? wasActive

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

        try await save(user, on: transaction)
    }

    // MARK: - Delete

    func delete(id: String, context: SCIMRequestContext) async throws {
        // Together, so that nobody stays a member of an organization whose
        // directory switched them off for good.
        try await db.transaction { transaction in
            try await SCIMExternalID.lock(organizationID: organizationID, on: transaction)
            let membership = try await ownedMembership(id: id, on: transaction)
            let user = membership.user
            let uuid = membership.$user.id
            if context.request.ifMatch != nil {
                let current = try await userToSCIMUser(user, context: context, on: transaction)
                try context.requireMatch(version: current.meta?.version)
            }

            // Soft delete - set scimActive to false, and revoke access immediately
            // (mirrors the SSF disable path): `disabledAt` makes the security
            // middleware and passkey login reject the user, and the epoch bump
            // invalidates existing sessions.
            user.scimActive = false
            if user.disabledAt == nil {
                user.disabledAt = Date()
            }
            user.sessionEpoch += 1
            try await user.save(on: transaction)

            // Remove the organization membership and everything held inside the
            // org — group memberships and role bindings
            // across the org's whole subtree (issue #485). Bindings the user
            // holds in other orgs are those orgs' grants and stay.
            try await membership.delete(on: transaction)
            try await OffboardingSweep.userLeftOrganization(
                userID: uuid, organizationID: organizationID, on: transaction)
            try await SCIMExternalID.deleteMapping(
                internalId: uuid, resourceType: .user, organizationID: organizationID, on: transaction)
        }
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
            try await applySort(query, to: userQuery)
            .sort(\.$createdAt)
            .sort(\.$id)
            .offset(query.offset)
            .limit(query.count)
            .all()

        // Convert to SCIM resources
        var scimUsers: [SCIMUser] = []
        for user in users {
            let scimUser = try await userToSCIMUser(user, context: context, on: db)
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

    /// Strato keeps one address per person: the primary one, or the first.
    private func primaryEmail(of resource: SCIMUser) -> SCIMMultiValuedAttribute<String>? {
        resource.emails?.first { $0.primary == true } ?? resource.emails?.first
    }

    private func profile(of resource: SCIMUser, displayName: String, emailType: String?) throws -> SCIMProfile {
        let profile = SCIMProfile(
            name: resource.name, derivedDisplayName: resource.displayName == nil ? displayName : nil,
            emailType: emailType)
        guard profile.isWithinLimits else {
            throw SCIMServerError.badRequest(
                detail: "The parts of a name can have up to \(SCIMProfile.maximumLength) characters each",
                scimType: .invalidValue)
        }
        return profile
    }

    private func userToSCIMUser(
        _ user: User, context: SCIMRequestContext, on db: any Database
    ) async throws -> SCIMUser {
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

        let profile = user.scimProfile
        var resource = SCIMUser(
            id: userID.uuidString,
            externalId: externalId,
            userName: user.username,
            name: profile?.name,
            // Only a name that Strato put together itself is left out. `sentDisplayName`
            // is the same in SQL.
            displayName: user.displayName == profile?.derivedDisplayName ? nil : user.displayName,
            active: user.scimActive,
            emails: [
                SCIMMultiValuedAttribute(
                    value: user.email,
                    type: profile?.emailType ?? SCIMProfile.defaultEmailType,
                    primary: true
                )
            ]
        )
        resource.meta = SCIMResourceMeta(
            resourceType: "User",
            created: user.createdAt,
            lastModified: user.updatedAt,
            location: location,
            version: try SCIMVersion.of(resource)
        )
        return resource
    }

    /// The display name that the directory sees, or null.
    private static var sentDisplayName: SQLQueryString {
        "NULLIF(users.display_name, users.scim_profile->>'derivedDisplayName')"
    }

    /// The type in `emails[type eq "work"].value`, in lower case like the whole path.
    private static func emailType(in attribute: String) -> String? {
        let prefix = "emails[type eq \"", suffix = "\"].value"
        guard attribute.hasPrefix(prefix), attribute.hasSuffix(suffix),
            attribute.count >= prefix.count + suffix.count
        else { return nil }
        let type = String(attribute.dropFirst(prefix.count).dropLast(suffix.count))
        return type.contains("\"") ? nil : type
    }

    private static func hasEmail(ofType type: String) -> SQLQueryString {
        """
        LOWER(COALESCE(users.scim_profile->>'emailType', \(bind: SCIMProfile.defaultEmailType))) = \(bind: type)
        """
    }

    private func applySort(_ query: SCIMServerQuery, to users: QueryBuilder<User>) throws -> QueryBuilder<User> {
        try SCIMQueryFilter.sort(users, by: query, schema: Self.schemaURI) { attribute in
            switch attribute {
            case "id": "users.id"
            case "username": SCIMQueryFilter.caseExact("users.username")
            case "displayname": SCIMQueryFilter.caseExact(Self.sentDisplayName)
            case "emails", "emails.value": SCIMQueryFilter.caseExact("users.email")
            case "active": "users.scim_active"
            case "externalid": SCIMQueryFilter.externalIDColumn(of: .user, schema: User.schema, in: organizationID)
            case "name.formatted": SCIMQueryFilter.caseExact("users.scim_profile->'name'->>'formatted'")
            case "name.givenname": SCIMQueryFilter.caseExact("users.scim_profile->'name'->>'givenName'")
            case "name.familyname": SCIMQueryFilter.caseExact("users.scim_profile->'name'->>'familyName'")
            case "meta.created": "users.created_at"
            case "meta.lastmodified": "users.updated_at"
            default: nil
            }
        }
    }

    private func applyFilter(_ filter: SCIMFilterExpression, to query: QueryBuilder<User>) throws -> QueryBuilder<User>
    {
        try SCIMQueryFilter.apply(
            filter, to: query,
            attribute: { path, op, value, query in
                try applyAttributeFilter(path: path, op: op, value: value, to: query)
            },
            present: { path, query in
                let attribute = SCIMQueryFilter.attributeName(path, schema: Self.schemaURI)
                switch attribute {
                case "id", "username", "emails", "emails.value", "active":
                    // Every account has them.
                    return query
                case "displayname":
                    return query.filter(.custom("\(Self.sentDisplayName) IS NOT NULL" as SQLQueryString))
                case "externalid":
                    return try SCIMQueryFilter.externalID(
                        op: .present, value: nil, of: .user, in: organizationID, to: query)
                default:
                    guard let type = Self.emailType(in: attribute) else {
                        throw SCIMQueryFilter.unsupported(attribute: path)
                    }
                    return query.filter(.custom(Self.hasEmail(ofType: type)))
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
        let attribute = SCIMQueryFilter.attributeName(path, schema: Self.schemaURI)

        // Whoever has no such value isn't equal to any, so `ne` finds them too.
        switch attribute {
        case "id":
            return try SCIMQueryFilter.id(op: op, value: text, to: query)

        case "username":
            return try SCIMQueryFilter.string(
                keyPath: \User.$username, column: "username", op: op, value: text, to: query)

        case "displayname":
            let name = Self.sentDisplayName
            if op == .notEqual {
                return query.filter(.custom("\(name) IS DISTINCT FROM \(bind: text)" as SQLQueryString))
            }
            return try SCIMQueryFilter.string(
                keyPath: \User.$displayName, column: "display_name", op: op, value: text,
                to: query.filter(.custom("\(name) IS NOT NULL" as SQLQueryString)))

        case "emails", "emails.value":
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
            guard let type = Self.emailType(in: attribute) else {
                throw SCIMQueryFilter.unsupported(attribute: path)
            }
            let hasType = Self.hasEmail(ofType: type)
            if op == .notEqual {
                return query.filter(
                    .custom("NOT (\(hasType) AND users.email = \(bind: text))" as SQLQueryString))
            }
            return try SCIMQueryFilter.string(
                keyPath: \User.$email, column: "email", op: op, value: text, to: query.filter(.custom(hasType)))
        }
    }

}
