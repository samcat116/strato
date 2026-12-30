import Fluent
import Foundation

/// Each row names one external identity. The same identity can be trusted by
/// multiple accounts. To change the identity, delete the trust and create another.
/// Safety: the mutable Fluent model stays within one database operation.
final class ServiceAccountOIDCTrust: Model, @unchecked Sendable {
    static let schema = "service_account_oidc_trusts"
    static let limit = 20

    @ID(key: .id) var id: UUID?
    @Parent(key: "service_account_id") var serviceAccount: ServiceAccount
    @Field(key: "name") var name: String
    @Field(key: "issuer") var issuer: String
    @Field(key: "audience") var audience: String
    @Field(key: "subject") var subject: String
    @Field(key: "claims") var claims: [String: String]
    /// IAMPrincipal.subject also identifies machine callers and survives deletion.
    @Field(key: "created_by") var createdBy: String
    @Timestamp(key: "created_at", on: .create) var createdAt: Date?
    @OptionalField(key: "last_used_at") var lastUsedAt: Date?

    init() {}
}
