import Fluent
import Foundation
import Vapor

/// Pending invitations confer no membership or permissions. Each instance
/// stays within one request and membership writes lock the organization.
final class OrganizationInvitation: Model, @unchecked Sendable {
    static let schema = "organization_invitations"

    @ID(key: .id) var id: UUID?
    @Parent(key: "user_id") var user: User
    @Parent(key: "organization_id") var organization: Organization
    @Field(key: "invited_by") var invitedBy: UUID
    /// What the invitee gets a policy for when they accept.
    @OptionalField(key: "role") var role: IAMRole?
    @Field(key: "expires_at") var expiresAt: Date

    init() {}

    init(userID: UUID, organizationID: UUID, invitedBy: UUID, role: IAMRole?) {
        self.$user.id = userID
        self.$organization.id = organizationID
        self.invitedBy = invitedBy
        self.role = role
        self.expiresAt = Date().addingTimeInterval(7 * 24 * 60 * 60)
    }
}

struct InvitableAccountResponse: Content {
    let accountID: UUID
    let username: String
    let displayName: String
}

struct OrganizationInvitationResponse: Content {
    let id: UUID
    let organizationID: UUID
    let organizationName: String
    let username: String
    let userEmail: String
    let role: IAMRole?
    let expiresAt: Date
}
