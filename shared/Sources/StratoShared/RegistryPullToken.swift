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

    /// Tags and digests share a pull scope, but different credentials never do.
    /// Keep the exact username bytes and a SHA-256 digest instead of the password.
    public struct CacheKey: Hashable, Sendable {
        private let registry: String
        private let repository: String
        private let username: Data?
        private let passwordDigest: Data?

        public init(reference: OCIImageReference, credential: (username: String, passwordDigest: Data)?) {
            registry = reference.registry
            repository = reference.repository
            username = credential.map { Data($0.username.utf8) }
            passwordDigest = credential?.passwordDigest
        }
    }

    /// Bound retention even when each pull uses a different repository or secret.
    public actor Cache {
        private var tokens: [CacheKey: RegistryPullToken] = [:]
        private let capacity: Int

        public init(capacity: Int = 256) {
            self.capacity = capacity
        }

        public func validToken(for key: CacheKey) -> RegistryPullToken? {
            guard let token = tokens[key] else { return nil }
            guard token.isReusable() else {
                tokens[key] = nil
                return nil
            }
            return token
        }

        public func store(_ token: RegistryPullToken?, for key: CacheKey) {
            guard capacity > 0, let token, token.isReusable() else {
                tokens[key] = nil
                return
            }
            if tokens.count >= capacity, tokens[key] == nil,
                let earliest = tokens.min(by: { $0.value.expiresAt < $1.value.expiresAt })
            {
                tokens[earliest.key] = nil
            }
            tokens[key] = token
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
