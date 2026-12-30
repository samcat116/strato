import Fluent
import Vapor

/// Authenticates an issued service account token independently of human CLI
/// sessions. The prefix keeps the bearer authenticators disjoint.
struct ServiceAccountTokenAuthenticator: AsyncBearerAuthenticator {
    typealias User = App.User

    func authenticate(bearer: BearerAuthorization, for request: Request) async throws {
        guard let token = try await token(of: bearer.token, for: request) else { return }
        guard token.dpopBinding == nil else { return }
        request.serviceAccountToken = token
    }

    func authenticate(dpopToken raw: String, for request: Request) async throws {
        guard let token = try await token(of: raw, for: request), let binding = token.dpopBinding else { return }
        _ = try await DPoPProof.verify(request, accessToken: raw, boundTo: binding)
        request.serviceAccountToken = token
    }

    private func token(of raw: String, for request: Request) async throws -> ServiceAccountAccessToken? {
        guard raw.hasPrefix("sat_") else { return nil }
        return try await ServiceAccountAccessToken.query(on: request.db)
            .filter(\.$tokenHash == ServiceAccountAccessToken.hash(raw))
            .filter(\.$expiresAt > Date())
            .with(\.$trust)
            .first()
    }
}

extension Request {
    private struct ServiceAccountTokenKey: StorageKey {
        typealias Value = ServiceAccountAccessToken
    }

    var serviceAccountToken: ServiceAccountAccessToken? {
        get { storage[ServiceAccountTokenKey.self] }
        set { storage[ServiceAccountTokenKey.self] = newValue }
    }
}
