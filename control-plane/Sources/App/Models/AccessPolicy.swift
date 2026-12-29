import Fluent
import Foundation
import Vapor

/// Whether a policy gives access or takes it away.
enum AccessPolicyEffect: String, Codable, Sendable, CaseIterable {
    case allow
    case block
}

/// What made a policy, and so what may change it.
enum AccessPolicyOrigin: String, Codable, Sendable, CaseIterable {
    /// A person or machine, through the API.
    case manual
    /// The role mapping of a sign-in provider. `origin_ref` is the provider.
    case signIn = "sign_in"
    /// An accepted invitation. From then on it is a policy like any other.
    case invitation
    /// A set of policy files. `origin_ref` is the name of the set.
    case files

    /// Whether people change it directly. The others change at their source.
    var isEditable: Bool {
        switch self {
        case .manual, .invitation: true
        case .signIn, .files: false
        }
    }
}

/// A policy: what it allows or blocks, for whom, where, and until when (#2002).
///
/// The names it lists are rows of their own, so that a check finds its policies
/// by index:
///
/// - For an allow, one `role_bindings` row for each pair of who and where.
/// - For a block, one `policy_entries` row for each who, except and where.
///
/// A policy whose last name or place is gone is deleted by a trigger, because it
/// can't match anything again.
///
/// A policy is data that is read with each request, so changing one takes
/// effect at once. Only a `condition` is compiled into the policy set, which is
/// why writes that touch one go through `PolicySetVersionService`.
///
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class AccessPolicy: Model, @unchecked Sendable {
    static let schema = "policies"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "organization_id")
    var organizationID: UUID

    /// Unique in the organization.
    @Field(key: "name")
    var name: String

    @OptionalField(key: "description")
    var description: String?

    @Enum(key: "effect")
    var effect: AccessPolicyEffect

    /// See `PolicyPermission`. Empty when `customRoleID` decides instead.
    @Field(key: "permissions")
    var permissions: [String]

    /// The custom role that decides the permissions, for a policy made from a
    /// binding of one. #2011 copies the role's permissions in and drops this.
    @OptionalField(key: "custom_role_id")
    var customRoleID: UUID?

    /// A block for every caller. Kept apart from the list of names, so that a
    /// block that loses its last name can't turn into one for everybody.
    @Field(key: "everyone")
    var everyone: Bool

    /// A Cedar expression that must also hold.
    @OptionalField(key: "condition")
    var condition: String?

    /// When it stops applying. Checked on every read, so nothing has to run then.
    @OptionalField(key: "ends_at")
    var endsAt: Date?

    @Enum(key: "origin")
    var origin: AccessPolicyOrigin

    @OptionalField(key: "origin_ref")
    var originRef: String?

    /// Goes up with every change, so that an edit of an outdated copy is refused.
    @Field(key: "revision")
    var revision: Int

    @OptionalField(key: "created_by")
    var createdBy: UUID?

    /// From when on its uses are recorded (`PolicyUsage`). The database sets it.
    @OptionalField(key: "usage_since")
    var usageSince: Date?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(
        id: UUID = UUID(), organizationID: UUID, name: String, description: String? = nil,
        effect: AccessPolicyEffect, permissions: [String], customRoleID: UUID? = nil, everyone: Bool = false,
        condition: String? = nil, endsAt: Date? = nil, origin: AccessPolicyOrigin = .manual,
        originRef: String? = nil, createdBy: UUID? = nil
    ) {
        self.id = id
        self.organizationID = organizationID
        self.name = name
        self.description = description
        self.effect = effect
        self.permissions = permissions
        self.customRoleID = customRoleID
        self.everyone = everyone
        self.condition = condition
        self.endsAt = endsAt
        self.origin = origin
        self.originRef = originRef
        self.revision = 1
        self.createdBy = createdBy
    }

    /// The role a server from before policies can read this as: one whole role
    /// and nothing else that narrows or widens it.
    var roleForOlderServers: UUID? {
        guard effect == .allow, condition == nil else { return nil }
        if let customRoleID { return customRoleID }
        guard permissions.count == 1 else { return nil }
        return PolicyPermission(permissions[0]).wholeRole?.seededID
    }
}

/// One name or place of a block.
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class AccessPolicyEntry: Model, @unchecked Sendable {
    static let schema = "policy_entries"

    enum Kind: String, Codable, Sendable {
        case who
        case except
        case `where`
    }

    @ID(key: .id)
    var id: UUID?

    @Field(key: "policy_id")
    var policyID: UUID

    @Enum(key: "kind")
    var kind: Kind

    /// An `IAMPrincipalType` for who and except, an `IAMNodeType` for where.
    @Field(key: "entity_type")
    var entityType: String

    @Field(key: "entity_id")
    var entityID: UUID

    init() {}

    init(policyID: UUID, principal: IAMPrincipal, kind: Kind) {
        self.policyID = policyID
        self.kind = kind
        self.entityType = principal.type.rawValue
        self.entityID = principal.id
    }

    init(policyID: UUID, place: IAMNode) {
        self.policyID = policyID
        self.kind = .where
        self.entityType = place.type.rawValue
        self.entityID = place.id
    }
}
