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
    /// The role mapping of a sign-in provider. `origin_ref` is the provider's ID
    /// (`SignInPolicies`).
    case signIn = "sign_in"
    /// An accepted invitation. From then on it is a policy like any other.
    case invitation
    /// A set of policy files. `origin_ref` is the name of the set.
    case files
}

/// A policy: what it allows or blocks, for whom, where, and until when (#2002).
///
/// The names it lists are rows of their own, so that a check finds its policies
/// by index:
///
/// - For an allow, one `role_bindings` row for each pair of who and where.
/// - For a block, one `policy_entries` row for each who, except and where.
///
/// What a row can't hold, the labels that narrow a place, is in `labels`.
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

    /// Nil for a policy that makes people system admins (`SystemAdmins`). The
    /// database allows no other without an organization.
    @OptionalField(key: "organization_id")
    var organizationID: UUID?

    /// Unique in the organization, or among those without one.
    @Field(key: "name")
    var name: String

    @OptionalField(key: "description")
    var description: String?

    @Enum(key: "effect")
    var effect: AccessPolicyEffect

    /// See `PolicyPermission`.
    @Field(key: "permissions")
    var permissions: [String]

    /// A block for every caller. Kept apart from the list of names, so that a
    /// block that loses its last name can't turn into one for everybody.
    @Field(key: "everyone")
    var everyone: Bool

    /// A Cedar expression that must also hold.
    @OptionalField(key: "condition")
    var condition: String?

    /// The labels it matches on (#2010). Nil when it matches on none.
    @OptionalField(key: "labels")
    var labels: StoredPolicyLabels?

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

    /// From when on not being used says something. A permission that was added
    /// yesterday isn't one that nobody needs.
    var countsUsage: Date? { [usageSince, updatedAt].compactMap(\.self).max() }

    /// The ID under which the policy is compiled and which the decision log names.
    static func decisionID(_ id: UUID) -> String { "\(decisionIDPrefix)\(id.uuidString.lowercased())" }
    static let decisionIDPrefix = "policy-"

    /// The policy behind an ID from the decision log, or nil for one of Strato's own.
    static func id(ofDecision id: String) -> UUID? {
        guard id.hasPrefix(decisionIDPrefix) else { return nil }
        return UUID(uuidString: String(id.dropFirst(decisionIDPrefix.count)))
    }

    static func names(of ids: some Sequence<UUID>, on db: any Database) async throws -> [UUID: String] {
        let ids = Set(ids)
        guard !ids.isEmpty else { return [:] }
        return try await query(on: db).filter(\.$id ~~ ids).field(\.$id).field(\.$name).all()
            .reduce(into: [:]) { names, policy in names[try policy.requireID()] = policy.name }
    }

    init() {}

    init(
        id: UUID = UUID(), organizationID: UUID?, name: String, description: String? = nil,
        effect: AccessPolicyEffect, permissions: [String], everyone: Bool = false,
        condition: String? = nil, labels: StoredPolicyLabels? = nil, endsAt: Date? = nil,
        origin: AccessPolicyOrigin = .manual,
        originRef: String? = nil, createdBy: UUID? = nil
    ) {
        self.id = id
        self.organizationID = organizationID
        self.name = name
        self.description = description
        self.effect = effect
        self.permissions = permissions
        self.everyone = everyone
        self.condition = condition
        self.labels = labels
        self.endsAt = endsAt
        self.origin = origin
        self.originRef = originRef
        self.revision = 1
        self.createdBy = createdBy
    }

    /// The built-in role this policy is the whole of: one role, and nothing else
    /// that narrows or widens it.
    var wholeRole: IAMRole? {
        guard effect == .allow, condition == nil, labels == nil, permissions.count == 1 else { return nil }
        return PolicyPermission(permissions[0]).wholeRole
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
