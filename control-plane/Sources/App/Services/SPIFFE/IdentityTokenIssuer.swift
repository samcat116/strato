import Foundation
import Vapor

/// Publishes the keys that sign workloads' identity tokens (JWT-SVIDs) as
/// OpenID Connect discovery documents (#1677).
///
/// Services that trust the tokens, such as a Ceph Object Gateway, find the keys
/// from the token's `iss` claim. SPIRE writes it, from its own `jwt_issuer`
/// setting, so that and `SPIFFE_JWT_ISSUER` have to be the same.
actor IdentityTokenIssuer {
    /// Where the routes are. The issuer's URL ends with it.
    static let path = "/api/public/identity"

    struct Discovery: Content, Equatable {
        let issuer: String
        let jwksURI: String
        let subjectTypes = ["public"]
        let responseTypes = ["id_token"]
        let algorithms = ["RS256", "ES256", "ES384"]

        private enum CodingKeys: String, CodingKey {
            case issuer
            case jwksURI = "jwks_uri"
            case subjectTypes = "subject_types_supported"
            case responseTypes = "response_types_supported"
            case algorithms = "id_token_signing_alg_values_supported"
        }

        init(issuer: String) {
            self.issuer = issuer
            jwksURI = issuer + "/keys"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            issuer = try container.decode(String.self, forKey: .issuer)
            jwksURI = try container.decode(String.self, forKey: .jwksURI)
        }
    }

    struct InvalidIssuer: Error, CustomStringConvertible {
        let issuer: String
        var description: String {
            "SPIFFE_JWT_ISSUER must be an http or https URL that ends in \(IdentityTokenIssuer.path), not '\(issuer)'"
        }
    }

    nonisolated let discovery: Discovery

    private let source: any JWTAuthoritySource
    private let logger: Logger
    /// SPIRE publishes a key long before it signs with it, except when an
    /// operator switches keys by hand.
    private let maximumAge: TimeInterval
    private var cached: (keys: Data, fetchedAt: Date)?
    private var fetch: Task<Data, any Error>?

    init(issuer: String, source: any JWTAuthoritySource, logger: Logger, maximumAge: TimeInterval = 60) throws {
        guard let url = URLComponents(string: issuer), url.scheme == "https" || url.scheme == "http",
            url.host?.isEmpty == false, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
            url.path.hasSuffix(Self.path)
        else { throw InvalidIssuer(issuer: issuer) }
        discovery = Discovery(issuer: issuer)
        self.source = source
        self.logger = logger
        self.maximumAge = maximumAge
    }

    /// The keys as a JWKS. When SPIRE can't be asked, the last known ones stay:
    /// without them nothing could use its identity elsewhere.
    func keys() async throws -> Data {
        if let cached, Date().timeIntervalSince(cached.fetchedAt) < maximumAge { return cached.keys }
        do {
            return try await fetched()
        } catch {
            guard let cached else { throw error }
            logger.warning(
                "Could not get the identity tokens' keys from SPIRE; publishing the last known ones",
                metadata: ["error": .string("\(error)")])
            // The next try waits, or every request would wait for SPIRE.
            self.cached?.fetchedAt = Date()
            return cached.keys
        }
    }

    /// Requests that arrive meanwhile share one fetch.
    private func fetched() async throws -> Data {
        if let fetch { return try await fetch.value }
        let task = Task { [source] in try await source.fetchJWKS() }
        fetch = task
        defer { fetch = nil }
        let keys = try await task.value
        cached = (keys, Date())
        return keys
    }
}

/// Serves an `IdentityTokenIssuer`. Public, as the keys are.
struct IdentityTokenIssuerController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let issuer = routes.grouped("api", "public", "identity")
        issuer.get(".well-known", "openid-configuration", use: discovery)
        issuer.get("keys", use: keys)
    }

    func discovery(req: Request) async throws -> IdentityTokenIssuer.Discovery {
        try issuer(req).discovery
    }

    func keys(req: Request) async throws -> Response {
        let issuer = try issuer(req)
        let keys: Data
        do {
            keys = try await issuer.keys()
        } catch {
            req.logger.error(
                "Could not get the identity tokens' keys from SPIRE", metadata: ["error": .string("\(error)")])
            throw Abort(.serviceUnavailable, reason: "The keys aren't available right now")
        }
        return Response(
            headers: ["Content-Type": "application/json; charset=utf-8", "Cache-Control": "public, max-age=60"],
            body: .init(data: keys))
    }

    private func issuer(_ req: Request) throws -> IdentityTokenIssuer {
        guard let issuer = req.application.identityTokenIssuer else {
            throw Abort(.notFound, reason: "This installation doesn't publish its identity tokens' keys")
        }
        return issuer
    }
}

extension Application {
    private struct IdentityTokenIssuerKey: StorageKey {
        typealias Value = IdentityTokenIssuer
    }

    /// Nil when `SPIFFE_JWT_ISSUER` isn't set, or SPIRE isn't.
    var identityTokenIssuer: IdentityTokenIssuer? {
        get { storage[IdentityTokenIssuerKey.self] }
        set { setStorageValue(IdentityTokenIssuerKey.self, to: newValue) }
    }

    func configureIdentityTokenIssuer() {
        guard let issuer = controlPlaneConfiguration.string(.spiffeJWTIssuer), !issuer.isEmpty else { return }
        guard let registration = spireRegistrationService else {
            logger.warning(
                """
                SPIFFE_JWT_ISSUER is set but SPIRE is not configured (needs SPIRE_ENABLED=true and \
                SPIRE_SERVER_API_ADDRESS); the identity tokens' keys will not be published
                """)
            return
        }
        do {
            identityTokenIssuer = try IdentityTokenIssuer(
                issuer: issuer, source: SPIREServerJWTAuthoritySource(registration: registration), logger: logger)
        } catch {
            // Nothing in Strato itself needs it, and Compose derives it from
            // BASE_URL, which older installations may lack.
            logger.error("The identity tokens' keys will not be published: \(error)")
        }
    }
}
