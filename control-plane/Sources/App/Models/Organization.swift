import Fluent
import SQLKit
import Vapor
import Foundation

/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class Organization: Model, @unchecked Sendable {
    static let schema = "organizations"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "name")
    var name: String

    @Field(key: "description")
    var description: String

    /// See `LabeledResource`.
    @Field(key: "labels")
    var labels: [String: String]

    @Field(key: "annotations")
    var annotations: [String: String]

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    // Relationships
    @Siblings(through: UserOrganization.self, from: \.$organization, to: \.$user)
    var users: [User]

    @Children(for: \.$organization)
    var organizationalUnits: [OrganizationalUnit]

    @Children(for: \.$organization)
    var projects: [Project]

    @Children(for: \.$organization)
    var groups: [Group]

    init() {}

    init(
        id: UUID? = nil,
        name: String,
        description: String,
        labels: [String: String] = [:],
        annotations: [String: String] = [:]
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.labels = labels
        self.annotations = annotations
    }
}

extension Organization: Content {}

// MARK: - User-Organization Relationship (Many-to-Many)

/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class UserOrganization: Model, @unchecked Sendable {
    static let schema = "user_organizations"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "user_id")
    var user: User

    @Parent(key: "organization_id")
    var organization: Organization

    // `role_id` stays in the table for one release, for servers that still show
    // it. What a member may do is in the policies.

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        userID: UUID,
        organizationID: UUID
    ) {
        self.id = id
        self.$user.id = userID
        self.$organization.id = organizationID
    }

    /// Those of these people who are in the organization. Locked, so that nobody
    /// who is leaving it right now gets back into a group after that has cleared
    /// their memberships.
    static func keepMembers(
        _ userIDs: [UUID], of organizationID: UUID, on transaction: any Database
    ) async throws -> Set<UUID> {
        guard let sql = transaction as? any SQLDatabase else { throw Abort(.internalServerError) }
        // Deleting an account holds the person first, and then their memberships.
        try await sql.raw("SELECT id FROM users WHERE id = ANY(\(bind: userIDs)) ORDER BY id FOR KEY SHARE").run()
        return Set(
            try await sql.raw(
                """
                SELECT user_id FROM user_organizations
                WHERE organization_id = \(bind: organizationID) AND user_id = ANY(\(bind: userIDs))
                ORDER BY user_id
                FOR SHARE
                """
            ).all(decodingColumn: "user_id", as: UUID.self))
    }
}

extension UserOrganization: Content {}

// MARK: - DTOs

struct CreateOrganizationRequest: Content, ValidatedRequestBody {
    var name: String
    // Optional: the frontend omits this when the description field is left
    // blank. Decoding a required field here 400s the whole create request.
    let description: String?
    var labels: [String: String]?
    var annotations: [String: String]?

    mutating func validate() throws {
        name = try Validate.name(name)
        try Validate.text(description)
        try Validate.labels(labels, annotations: annotations)
    }
}

struct UpdateOrganizationRequest: Content, ValidatedRequestBody {
    var name: String?
    let description: String?
    var labels: [String: String]?
    var annotations: [String: String]?

    mutating func validate() throws {
        name = try Validate.name(name)
        try Validate.text(description)
        try Validate.labels(labels, annotations: annotations)
    }
}

struct OrganizationResponse: Content {
    let id: UUID?
    let name: String
    let description: String
    let labels: [String: String]
    let annotations: [String: String]
    let createdAt: Date?
    let userRole: UUID?

    init(from organization: Organization, userRole: UUID? = nil) {
        self.id = organization.id
        self.name = organization.name
        self.description = organization.description
        self.labels = organization.labels
        self.annotations = organization.annotations
        self.createdAt = organization.createdAt
        self.userRole = userRole
    }
}

struct OrganizationMemberResponse: Content {
    let id: UUID?
    let username: String
    let displayName: String
    let email: String
    /// The canonical `iam_roles` id, or nil for bare membership.
    let role: UUID?
    /// The role's human-readable name, or nil for bare membership.
    let roleDisplayName: String?
    let joinedAt: Date?
    /// The labels they carry from groups of this organization. Nil when the caller
    /// may not read its groups.
    let labels: [CarriedLabel]?
}

// MARK: - Helper Methods

extension Project {
    /// Every project of an organization, given the ids of its folders: those
    /// hanging directly off the organization plus those inside any folder.
    static func all(
        inOrganization organizationID: UUID, folders folderIDs: [UUID], matching filters: [MetadataFilter] = [],
        on db: Database
    ) async throws -> [Project] {
        try await all(inOrganizations: [organizationID], folders: folderIDs, matching: filters, on: db)
    }

    /// Every project rooted in any of `organizationIDs`, including projects
    /// nested in `folderIDs`, in the name order promised by the list APIs.
    static func all(
        inOrganizations organizationIDs: [UUID], folders folderIDs: [UUID], matching filters: [MetadataFilter] = [],
        on db: Database
    ) async throws -> [Project] {
        let projects = try await Project.query(on: db)
            .group(.or) { anyProject in
                if !organizationIDs.isEmpty {
                    anyProject.filter(\.$organization.$id ~~ organizationIDs)
                }
                if !folderIDs.isEmpty {
                    anyProject.filter(\.$organizationalUnit.$id ~~ folderIDs)
                }
            }
            .filter(filters)
            .all()
        return inListOrder(projects)
    }

    /// The projects named by `ids`, or every project when `ids` is nil, in the
    /// name order promised by the list APIs.
    static func all(
        ids: [UUID]?, matching filters: [MetadataFilter] = [], on db: Database
    ) async throws -> [Project] {
        let query = try Project.query(on: db).filter(filters)
        if let ids {
            query.filter(\.$id ~~ ids)
        }
        return inListOrder(try await query.all())
    }

    private static func inListOrder(_ projects: [Project]) -> [Project] {
        projects.sorted {
            if $0.name != $1.name { return $0.name < $1.name }
            return ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "")
        }
    }
}
