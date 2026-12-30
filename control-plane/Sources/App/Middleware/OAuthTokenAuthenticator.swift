import Fluent
import Vapor

/// Authenticates CLI access tokens (prefix `st_`) minted by the OAuth device
/// grant. A token that is bound to a key only counts with a proof of that key
/// (`Authorization: DPoP`), any other only as a bearer token.
///
/// Mirrors `APIKeyAuthenticator`: each bearer authenticator guards on its own
/// token prefix so both can run from `BearerAuthorizationHeaderAuthenticator`
/// without stepping on each other.
struct OAuthTokenAuthenticator: AsyncBearerAuthenticator {
    typealias User = App.User

    func authenticate(bearer: BearerAuthorization, for request: Request) async throws {
        guard let session = try await session(of: bearer.token, for: request) else { return }
        guard session.dpopBinding == nil else {
            // Whoever sent this has the token but not the key (RFC 9449 §7.2).
            request.logger.warning(
                "Refusing a CLI access token without the proof it needs",
                metadata: [
                    "strato.session.kind": .string("oauth"),
                    "strato.session.id": .string(session.id?.uuidString ?? "unknown"),
                ])
            return
        }
        logIn(session, for: request)
    }

    func authenticate(dpopToken token: String, for request: Request) async throws {
        guard let session = try await session(of: token, for: request), let binding = session.dpopBinding
        else { return }
        _ = try await DPoPProof.verify(request, accessToken: token, boundTo: binding)
        logIn(session, for: request)
    }

    private func session(of token: String, for request: Request) async throws -> CLISession? {
        guard token.hasPrefix("st_") else {
            return nil  // Not a CLI access token, skip this authenticator
        }

        let hashedToken = CLISession.hashToken(token)

        guard
            let session = try await CLISession.query(on: request.db)
                .filter(\.$accessTokenHash == hashedToken)
                .with(\.$user)
                .first()
        else {
            return nil  // Unknown token
        }

        guard !session.isRevoked, !session.isAccessTokenExpired else {
            return nil  // Revoked session or expired access token; CLI must refresh
        }
        return session
    }

    private func logIn(_ session: CLISession, for request: Request) {
        session.recordUsage(ip: request.trustedClientIP, on: request.application)

        request.auth.login(session.user)
        request.storage[CLISessionStorageKey.self] = session
    }
}

struct CLISessionStorageKey: StorageKey {
    typealias Value = CLISession
}

extension Request {
    var cliSession: CLISession? {
        get { storage[CLISessionStorageKey.self] }
        set { storage[CLISessionStorageKey.self] = newValue }
    }
}
