import Fluent
import Foundation

/// The policies that sign-in makes from a provider's role mapping (#2009).
///
/// Sign-in changes only these. What someone else gave a person stays, so losing
/// a group at the identity provider takes away what the group gave and nothing
/// more.
enum SignInPolicies {
    /// Gives a person exactly this role on the organization by sign-in, or none.
    /// The caller holds the person and the organization
    /// (`RoleBindingService.withMembershipNodeLocked`).
    ///
    /// - Returns: false when it would have taken the last administrator, who then
    ///   keeps the role.
    static func set(
        roleID: UUID?, for userID: UUID, organizationID: UUID, provider: UUID, on db: any Database
    ) async throws -> Bool {
        let rows = try await RoleBinding.query(on: db)
            .join(AccessPolicy.self, on: \RoleBinding.$policyID == \AccessPolicy.$id)
            .filter(AccessPolicy.self, \.$origin == .signIn)
            .filter(\.$principalType == IAMPrincipalType.user.rawValue)
            .filter(\.$principalID == userID)
            .filter(\.$nodeType == IAMNodeType.organization.rawValue)
            .filter(\.$nodeID == organizationID)
            .all()
        let policies = try rows.map { try $0.joined(AccessPolicy.self) }
        let isRight = roleID.map { rows.map(\.roleID) == [$0] } ?? rows.isEmpty
        // The provider is also what tells whether people may change it.
        if isRight, policies.allSatisfy({ $0.originRef == provider.uuidString }) { return true }

        // Only accounts that can sign in count, or the organization would be
        // locked out all the same.
        if roleID != IAMRole.admin.seededID,
            try await OrganizationAdmins.hasLasting(organizationID, on: db),
            try await !OrganizationAdmins.hasLasting(
                organizationID, withoutPolicies: policies.compactMap(\.id), on: db)
        {
            return false
        }
        try await RoleBinding.query(on: db).filter(\.$id ~~ rows.compactMap(\.id)).delete()
        if let roleID {
            try await RoleBindingService.insert(
                principalType: .user, principalID: userID, roleID: roleID,
                nodeType: .organization, nodeID: organizationID, createdBy: nil,
                origin: .signIn, originRef: provider.uuidString, on: db)
        }
        return true
    }

    /// Which of these policies a provider still keeps up to date. A change to one
    /// of them would be undone, or would outlive the group it stands for.
    ///
    /// Without its provider, or once the provider maps no roles, a policy is one
    /// like any other.
    static func kept(among policies: [AccessPolicy], on db: any Database) async throws -> Set<UUID> {
        let made = policies.filter { $0.origin == .signIn }
        let providers = Set(made.compactMap { $0.originRef.flatMap { UUID(uuidString: $0) } })
        guard !providers.isEmpty else { return [] }
        let mapping = Set(
            try await OIDCProvider.query(on: db).filter(\.$id ~~ providers).all()
                .filter { $0.enabled && $0.mapsOrganizationRole }.compactMap { $0.id?.uuidString })
        return Set(made.filter { $0.originRef.map(mapping.contains) ?? false }.compactMap(\.id))
    }

    /// The provider that gave this role, for a binding from before policies. Those
    /// say only that no person made it.
    static func provider(of binding: RoleBinding, on db: any Database) async throws -> UUID? {
        guard binding.createdBy == nil, binding.principalType == IAMPrincipalType.user.rawValue,
            binding.nodeType == IAMNodeType.organization.rawValue,
            let user = try await User.query(on: db).filter(\.$id == binding.principalID)
                .with(\.$oidcProvider).first(),
            let provider = user.oidcProvider, provider.$organization.id == binding.nodeID,
            provider.mapsOrganizationRole
        else { return nil }
        return try provider.requireID()
    }
}
