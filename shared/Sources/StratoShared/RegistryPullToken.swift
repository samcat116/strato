import Foundation

/// A short-lived registry bearer token scoped to a repository.
public struct RegistryPullToken: Sendable {
    public let token: String
    public let expiresAt: Date

    public init(token: String, expiresAt: Date) {
        self.token = token
        self.expiresAt = expiresAt
    }

    /// Allow time to deliver the token to an agent or start another request.
    public func isReusable(at now: Date = Date()) -> Bool {
        expiresAt.timeIntervalSince(now) > 30
    }

    /// Tags and digests in the same repository use the same pull scope.
    public struct CacheKey: Hashable, Sendable {
        private let registry: String
        private let repository: String
        private let username: String

        public init(reference: OCIImageReference, username: String?) {
            registry = reference.registry
            repository = reference.repository
            self.username = username ?? ""
        }
    }

    /// Distribution token endpoints can return either spelling of the token.
    public struct Response: Decodable, Sendable {
        private let token: String?
        private let accessToken: String?
        private let expiresIn: Int?

        private enum CodingKeys: String, CodingKey {
            case token
            case accessToken = "access_token"
            case expiresIn = "expires_in"
        }

        /// The distribution specification defaults a missing lifetime to 60 seconds.
        public func pullToken(receivedAt: Date = Date()) -> RegistryPullToken? {
            guard let value = token ?? accessToken, !value.isEmpty else { return nil }
            return RegistryPullToken(
                token: value, expiresAt: receivedAt.addingTimeInterval(TimeInterval(expiresIn ?? 60)))
        }
    }
}
