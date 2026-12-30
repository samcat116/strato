import Fluent
import Foundation

/// A Strato credential for one service account and one outside issuer trust.
/// The raw value is returned only at issuance; the database keeps its hash.
final class ServiceAccountAccessToken: Model, @unchecked Sendable {
    static let schema = "service_account_access_tokens"
    static let lifetime: TimeInterval = 3600

    @ID(key: .id) var id: UUID?
    @Field(key: "token_hash") var tokenHash: String
    @Parent(key: "service_account_id") var serviceAccount: ServiceAccount
    @Parent(key: "trust_id") var trust: ServiceAccountOIDCTrust
    @Field(key: "expires_at") var expiresAt: Date
    @OptionalField(key: "dpop_key_thumbprint") var dpopKeyThumbprint: String?
    @OptionalField(key: "dpop_server") var dpopServer: String?
    @Timestamp(key: "created_at", on: .create) var createdAt: Date?

    init() {}

    init(serviceAccountID: UUID, trustID: UUID, tokenHash: String, expiresAt: Date, dpopBinding: DPoPBinding? = nil) {
        self.$serviceAccount.id = serviceAccountID
        self.$trust.id = trustID
        self.tokenHash = tokenHash
        self.expiresAt = expiresAt
        self.dpopKeyThumbprint = dpopBinding?.keyThumbprint
        self.dpopServer = dpopBinding?.server
    }

    var dpopBinding: DPoPBinding? {
        DPoPBinding(keyThumbprint: dpopKeyThumbprint, server: dpopServer)
    }

    static func generate() -> String {
        "sat_\(String.randomAlphanumeric(length: 16))_\(SecureToken.generate(length: 32))"
    }

    static func hash(_ token: String) -> String { SecureToken.sha256Hex(token) }
}
