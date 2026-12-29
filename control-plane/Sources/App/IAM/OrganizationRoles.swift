import Fluent
import Foundation

/// The role that the older member endpoints show for a person: the highest one
/// that a policy gives them on the organization by name (#2009).
///
/// Nil for someone without such a policy. Groups and policies that say more than
/// a role don't show here, so this says less than `/api/policies?who=` does.
enum OrganizationRoles {
    /// - Parameter userID: nil for a machine, which has no membership to show.
    static func of(
        _ userID: UUID?, in organizationIDs: [UUID], on db: any Database
    ) async throws -> [UUID: UUID] {
        guard let userID, !organizationIDs.isEmpty else { return [:] }
        let rows = try await people(in: organizationIDs, on: db).filter(\.$principalID == userID).all()
        return highest(of: rows, by: \.nodeID)
    }

    /// By person.
    static func ofMembers(of organizationID: UUID, on db: any Database) async throws -> [UUID: UUID] {
        highest(of: try await people(in: [organizationID], on: db).all(), by: \.principalID)
    }

    private static func people(in organizationIDs: [UUID], on db: any Database) -> QueryBuilder<RoleBinding> {
        RoleBinding.query(on: db)
            .filter(\.$principalType == IAMPrincipalType.user.rawValue)
            .filter(\.$nodeType == IAMNodeType.organization.rawValue)
            .filter(\.$nodeID ~~ organizationIDs)
            .filter(\.$roleID != RoleBinding.noRoleID)
            .active()
    }

    private static func highest(of rows: [RoleBinding], by key: (RoleBinding) -> UUID) -> [UUID: UUID] {
        let order = [IAMRole.viewer, .operator, .editor, .admin].map(\.seededID)
        let rank = { (id: UUID) in order.firstIndex(of: id) ?? -1 }
        return rows.reduce(into: [:]) { roles, row in
            guard let other = roles[key(row)] else { return roles[key(row)] = row.roleID }
            if rank(row.roleID) > rank(other) { roles[key(row)] = row.roleID }
        }
    }
}
