import Fluent
import Foundation
import SQLKit

/// Who administers an organization by name, which is what keeps it from locking
/// everyone out.
enum OrganizationAdmins {
    /// Rows that give their principal everything `admin` allows on an
    /// organization, with no condition: the role itself, or a policy that lists
    /// `admin` among other permissions.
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
            .active(at: now)
    }

    /// Whether the organization would have no lasting administrator without this
    /// person: they are one, and nobody else is who can sign in and whose role
    /// has no end date.
    ///
    /// Only people named directly count. A group can lose its members, and a
    /// machine can't invite anyone.
    static func isLast(_ userID: UUID, of organizationID: UUID, on db: any Database) async throws -> Bool {
        func people() -> QueryBuilder<RoleBinding> {
            bindings(on: db)
                .filter(\.$principalType == IAMPrincipalType.user.rawValue)
                .filter(\.$nodeID == organizationID)
        }
        guard try await people().filter(\.$principalID == userID).first() != nil else { return false }
        return try await people()
            .filter(\.$principalID != userID)
            .filter(\.$expiresAt == nil)
            .join(User.self, on: \RoleBinding.$principalID == \User.$id)
            .filter(User.self, \.$disabledAt == nil)
            .group(.or) { active in
                active.filter(User.self, \.$scimProvisioned == false)
                active.filter(User.self, \.$scimActive == true)
            }
            .first() == nil
    }
}
