import Fluent
import SQLKit
import Vapor
import Foundation

/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class Group: Model, @unchecked Sendable {
    static let schema = "groups"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "name")
    var name: String

    @Field(key: "description")
    var description: String

    @Parent(key: "organization_id")
    var organization: Organization

    // SCIM provisioning field
    @Field(key: "scim_provisioned")
    var scimProvisioned: Bool

    /// Everyone and everything in the group carries these (`GroupMembers`).
    @Field(key: "labels")
    var labels: [String: String]

    @Field(key: "annotations")
    var annotations: [String: String]

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    // Relationships
    @Siblings(through: UserGroup.self, from: \.$group, to: \.$user)
    var users: [User]

    init() {}

    init(
        id: UUID? = nil,
        name: String,
        description: String,
        organizationID: UUID,
        scimProvisioned: Bool = false,
        annotations: [String: String] = [:]
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.$organization.id = organizationID
        self.scimProvisioned = scimProvisioned
        self.labels = [:]
        self.annotations = annotations
    }
}

extension Group: Content {}

// MARK: - User-Group Relationship (Many-to-Many)

/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class UserGroup: Model, @unchecked Sendable {
    static let schema = "user_groups"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "user_id")
    var user: User

    @Parent(key: "group_id")
    var group: Group

    /// Who added them. Nil when nobody wrote it down (`RecordGroupMemberSource`).
    @OptionalField(key: "source")
    var source: Source?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    enum Source: String, Codable, Sendable {
        case manual
        case scim
        case signIn = "sign_in"
        /// Both named them, so they stay while either still does.
        case scimAndSignIn = "scim_and_sign_in"
    }

    init() {}

    init(
        id: UUID? = nil,
        userID: UUID,
        groupID: UUID,
        source: Source? = nil
    ) {
        self.id = id
        self.source = source
        self.$user.id = userID
        self.$group.id = groupID
    }

    /// When the user is already a member, only notes that a provider named them.
    static func add(userID: UUID, toGroup groupID: UUID, source: Source, on db: any Database) async throws {
        let membership = UserGroup(userID: userID, groupID: groupID, source: source)
        membership.createdAt = Date()
        guard try await !membership.insertUnlessPresent(on: db), source != .manual else { return }
        guard let sql = db as? any SQLDatabase else { throw Abort(.internalServerError) }
        let both = Source.scimAndSignIn.rawValue
        try await sql.raw(
            """
            UPDATE user_groups
            SET source = CASE WHEN source IN ('scim', 'sign_in') THEN \(bind: both) ELSE \(bind: source.rawValue) END
            WHERE user_id = \(bind: userID) AND group_id = \(bind: groupID)
                AND (source IS NULL OR source NOT IN (\(bind: source.rawValue), \(bind: both)))
            """
        ).run()
    }
}

extension UserGroup: Content {}

// MARK: - DTOs

struct CreateGroupRequest: Content, ValidatedRequestBody {
    var name: String
    let description: String
    var labels: [String: String]? = nil
    var annotations: [String: String]? = nil

    mutating func validate() throws {
        name = try Validate.name(name)
        try Validate.text(description)
        try Validate.labels(labels, annotations: annotations)
    }
}

struct UpdateGroupRequest: Content, ValidatedRequestBody {
    var name: String?
    let description: String?
    var labels: [String: String]? = nil
    var annotations: [String: String]? = nil

    mutating func validate() throws {
        name = try Validate.name(name)
        try Validate.text(description)
        try Validate.labels(labels, annotations: annotations)
    }
}

struct GroupResponse: Content {
    let id: UUID?
    let name: String
    let description: String
    let organizationId: UUID
    let labels: [String: String]
    let annotations: [String: String]
    let memberCount: Int?
    /// Service accounts, VMs, sandboxes and other workloads.
    let machineCount: Int?
    /// What fills it from outside Strato, if anything does.
    let managedBy: GroupManager?
    let createdAt: Date?

    init(
        from group: Group, memberCount: Int? = nil, machineCount: Int? = nil, managedBy: GroupManager? = nil
    ) {
        self.managedBy = managedBy
        self.id = group.id
        self.name = group.name
        self.description = group.description
        self.organizationId = group.$organization.id
        self.labels = group.labels
        self.annotations = group.annotations
        self.memberCount = memberCount
        self.machineCount = machineCount
        self.createdAt = group.createdAt
    }
}

struct GroupMemberResponse: Content {
    let id: UUID?
    let username: String
    let displayName: String
    let email: String
    /// Who added them, when that was written down.
    let source: UserGroup.Source?
    /// Whether a provider decides about them, so that nobody removes them by hand.
    let managed: Bool
    let joinedAt: Date?

    init(from user: User, source: UserGroup.Source? = nil, managed: Bool = false, joinedAt: Date? = nil) {
        self.source = source
        self.managed = managed
        self.id = user.id
        self.username = user.username
        self.displayName = user.displayName
        self.email = user.email
        self.joinedAt = joinedAt
    }
}

struct AddGroupMemberRequest: Content {
    let userIds: [UUID]
}

struct RemoveGroupMemberRequest: Content {
    let userIds: [UUID]
}

// MARK: - Helper Methods

extension Group {
    /// Get member count for this group
    func getMemberCount(on db: Database) async throws -> Int {
        return try await Int(self.$users.query(on: db).count())
    }

    /// Check if a user is a member of this group
    func hasMember(_ userID: UUID, on db: Database) async throws -> Bool {
        let membership = try await UserGroup.query(on: db)
            .filter(\.$group.$id, .equal, self.id!)
            .filter(\.$user.$id, .equal, userID)
            .first()

        return membership != nil
    }

    /// Add a user to this group
    func addMember(_ userID: UUID, source: UserGroup.Source = .manual, on db: Database) async throws {
        try await UserGroup.add(userID: userID, toGroup: self.id!, source: source, on: db)
    }

    /// Remove a user from this group
    func removeMember(_ userID: UUID, on db: Database) async throws {
        try await UserGroup.query(on: db)
            .filter(\.$group.$id, .equal, self.id!)
            .filter(\.$user.$id, .equal, userID)
            .delete()
    }

    /// Get all members of this group with their join dates
    func getMembersWithJoinDates(on db: Database) async throws -> [GroupMemberResponse] {
        let memberships = try await UserGroup.query(on: db)
            .filter(\.$group.$id, .equal, self.id!)
            .with(\.$user)
            .all()

        let id = try requireID()
        let manager = try await GroupManager.of([id], on: db)[id]
        return memberships.map { membership in
            GroupMemberResponse(
                from: membership.user,
                source: membership.source,
                managed: manager?.decides(
                    about: membership.source, using: membership.user.$oidcProvider.id) ?? false,
                joinedAt: membership.createdAt
            )
        }
    }
}
