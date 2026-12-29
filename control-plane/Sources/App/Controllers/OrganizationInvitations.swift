import Fluent
import Foundation
import Vapor

extension OrganizationController {
    static func requireNonMember(_ userID: UUID, organizationID: UUID, on db: any Database) async throws {
        if try await UserOrganization.query(on: db)
            .filter(\.$user.$id == userID)
            .filter(\.$organization.$id == organizationID)
            .first() != nil
        {
            throw Abort(.conflict, reason: "User is already a member of this organization")
        }
    }

    /// Asks for a person: machines aren't invited to organizations, a role is
    /// all they need.
    func myInvitations(req: Request) async throws -> [OrganizationInvitationResponse] {
        let userID = try req.requireActingUser("Reading your invitations").requireID()
        try await req.authorize("user:read", on: IAMNode(type: .user, id: userID))
        return try await invitations(for: .user(userID), on: req.db)
    }

    func sentInvitations(req: Request) async throws -> [OrganizationInvitationResponse] {
        let orgID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")
        try await OrganizationAccessService.requireAdmin(organizationID: orgID, on: req)
        return try await invitations(for: .organization(orgID), on: req.db)
    }

    private enum InvitationScope {
        case user(UUID)
        case organization(UUID)
    }

    private func invitations(
        for scope: InvitationScope, on db: any Database
    ) async throws -> [OrganizationInvitationResponse] {
        let query = OrganizationInvitation.query(on: db)
        switch scope {
        case .user(let id): query.filter(\.$user.$id == id)
        case .organization(let id): query.filter(\.$organization.$id == id)
        }
        let pending = try await query.filter(\.$expiresAt > Date())
            .with(\.$organization).with(\.$user).sort(\.$expiresAt).all()
        let names = try await RoleDisplayNames.forRoleIDs(pending.compactMap(\.roleID), on: db)
        return try pending.map {
            OrganizationInvitationResponse(
                id: try $0.requireID(), organizationID: $0.$organization.id,
                organizationName: $0.organization.name, userEmail: $0.user.email,
                roleDisplayName: $0.roleID.map(names.displayName(forRoleID:)), expiresAt: $0.expiresAt)
        }
    }

    func acceptInvitation(req: Request) async throws -> HTTPStatus {
        let userID = try req.requireActingUser("Accepting an invitation").requireID()
        try await req.authorize("user:update", on: IAMNode(type: .user, id: userID))
        let orgID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")
        let invitationID = try req.requireUUIDParameter("invitationID", reason: "Invalid invitation ID")
        let node = IAMNode(type: .organization, id: orgID)

        try await RoleBindingService.withMembershipNodeLocked(node, on: req.db) { db in
            guard let invite = try await OrganizationInvitation.find(invitationID, on: db),
                invite.$organization.id == orgID, invite.$user.id == userID, invite.expiresAt > Date()
            else {
                throw Abort(.notFound, reason: "Invitation not found or expired")
            }
            // The inviter may have lost authority while the invitation was pending.
            guard let inviter = try await User.find(invite.invitedBy, on: db),
                inviter.disabledAt == nil, !inviter.scimProvisioned || inviter.scimActive,
                try await IAMAuthorizer.authorize(
                    userID: invite.invitedBy, action: "org:update", node: node,
                    context: IAMCheckContext(path: req.url.path, method: req.method.rawValue, requestID: req.id),
                    state: IAMRequestAuthState(), app: req.application, db: db
                ).allowed
            else {
                throw Abort(.forbidden, reason: "Inviter can no longer manage this organization")
            }

            try await Self.requireNonMember(userID, organizationID: orgID, on: db)
            try await UserOrganization(userID: userID, organizationID: orgID, roleID: invite.roleID).save(on: db)
            if let roleID = invite.roleID {
                _ = try await MemberRoleResolver.resolve(roleID, scopeNode: node, on: db)
                try await RoleBindingService.insertExclusiveGrant(
                    principalType: .user, principalID: userID, roleID: roleID,
                    node: node, createdBy: invite.invitedBy, origin: .invitation, on: db)
            }
            try await User.query(on: db)
                .filter(\.$id == userID)
                .filter(\.$currentOrganizationId == nil)
                .set(\.$currentOrganizationId, to: orgID)
                .update()
            try await invite.delete(on: db)
        }
        return .noContent
    }

    /// Invitees can decline their own invitation. Admins can withdraw one.
    func cancelInvitation(req: Request) async throws -> HTTPStatus {
        let caller = try req.requireActingPrincipal()
        let orgID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")
        let invitationID = try req.requireUUIDParameter("invitationID", reason: "Invalid invitation ID")
        let node = IAMNode(type: .organization, id: orgID)
        let refused = try await RoleBindingService.withMembershipNodeLocked(node, on: req.db) {
            db -> (action: String, node: IAMNode, decision: CedarCheckDecision)? in
            guard let invite = try await OrganizationInvitation.find(invitationID, on: db),
                invite.$organization.id == orgID
            else { throw Abort(.notFound, reason: "Invitation not found") }
            // Keep authorization on the connection holding the organization
            // lock. Other cancellations may already be waiting on that lock.
            let declining = caller == .user(invite.$user.id)
            let action = declining ? "user:update" : "org:update"
            let asked = declining ? IAMNode(type: .user, id: caller.id) : node
            let decision = try await IAMAuthorizer.authorize(
                principal: caller, action: action, node: asked,
                context: IAMCheckContext(path: req.url.path, method: req.method.rawValue, requestID: req.id),
                state: req.iamAuthState, app: req.application, db: db)
            guard decision.allowed else { return (action, asked, decision) }
            try await invite.delete(on: db)
            return nil
        }
        // Explained after the lock is gone, since that reads on other connections.
        if let refused {
            throw try await req.refusal(
                of: refused.action, on: refused.node, "Insufficient permissions to cancel this invitation",
                decision: refused.decision)
        }
        return .noContent
    }
}
