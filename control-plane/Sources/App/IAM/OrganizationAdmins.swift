import Fluent
import Foundation
import SQLKit

/// Who administers an organization by name, which is what keeps it from locking
/// everyone out.
enum OrganizationAdmins {
    /// Rows that give their principal everything `admin` allows on an
    /// organization, whatever its labels and with no condition: the role itself, or a
    /// policy that lists `admin` among other permissions.
    static func bindings(at now: Date = Date(), on db: any Database) -> QueryBuilder<RoleBinding> {
        RoleBinding.query(on: db)
            .join(AccessPolicy.self, on: \RoleBinding.$policyID == \AccessPolicy.$id, method: .left)
            .filter(\.$nodeType == IAMNodeType.organization.rawValue)
            .group(.or) { admin in
                admin.filter(\.$roleID == IAMRole.admin.seededID)
                admin.filter(
                    .sql(
                        embed: """
                            (policies.permissions @> ARRAY[\(bind: IAMRole.admin.rawValue)]
                             AND policies.condition IS NULL)
                            """))
            }
            .filter(
                .sql(
                    unsafeRaw: """
                        NOT EXISTS (
                            SELECT 1 FROM jsonb_array_elements(policies.labels->'places') place
                            WHERE lower(place->>'id') = role_bindings.node_id::text
                        )
                        """)
            )
            .active(at: now)
    }

    /// Whether the organization would have no lasting administrator without this
    /// person.
    static func isLast(_ userID: UUID, of organizationID: UUID, on db: any Database) async throws -> Bool {
        guard
            try await people(of: organizationID, on: db).filter(\.$principalID == userID).first() != nil
        else { return false }
        return try await !hasLasting(organizationID, besides: userID, on: db)
    }

    /// Whether someone administers the organization who can sign in and whose
    /// role has no end date.
    ///
    /// Only people named directly count. A group can lose its members, and a
    /// machine can't invite anyone.
    static func hasLasting(
        _ organizationID: UUID, besides excluded: UUID? = nil, withoutPolicies replaced: [UUID] = [],
        on db: any Database
    ) async throws -> Bool {
        let query = people(of: organizationID, on: db)
            .filter(\.$expiresAt == nil)
            .join(User.self, on: \RoleBinding.$principalID == \User.$id)
            .canSignIn()
        if let excluded { query.filter(\.$principalID != excluded) }
        if !replaced.isEmpty {
            query.group(.or) { other in
                other.filter(\.$policyID == nil)
                other.filter(\.$policyID !~ replaced)
            }
        }
        return try await query.first() != nil
    }

    /// Whether a policy that isn't saved yet would name a lasting administrator.
    static func wouldLast(
        _ draft: AccessPolicyDraft, of organizationID: UUID, on db: any Database
    ) async throws -> Bool {
        guard draft.effect == .allow, draft.customRoleID == nil,
            draft.permissions.contains(IAMRole.admin.rawValue), draft.condition == nil, draft.endsAt == nil,
            draft.names.places.contains(IAMNode(type: .organization, id: organizationID)),
            draft.names.narrowing.places[IAMNode(type: .organization, id: organizationID)] == nil
        else { return false }
        let people = draft.names.who.filter { $0.type == .user }.map(\.id)
        guard !people.isEmpty else { return false }
        return try await User.query(on: db).filter(\.$id ~~ people).canSignIn().first() != nil
    }

    private static func people(of organizationID: UUID, on db: any Database) -> QueryBuilder<RoleBinding> {
        bindings(on: db)
            .filter(\.$principalType == IAMPrincipalType.user.rawValue)
            .filter(\.$nodeID == organizationID)
    }
}
