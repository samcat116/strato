import Fluent
import Foundation
import JWT
import Vapor

/// Verifies an outside identity for one account. Only the database selects a
/// discovery URL. Neither the unverified token nor its header can supply one.
struct ExternalOIDCVerifier: Sendable {
    enum VerificationResult {
        case accepted(UUID)
        case refused(String)
    }
    private let keys: IssuerKeys
    private let now: @Sendable () -> Date

    init(
        client: GuardedHTTPClient, configuration: ControlPlaneConfiguration,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.keys = IssuerKeys(client: client, configuration: configuration, now: now)
        self.now = now
    }

    /// The exchange must still reference this trust in its insert transaction.
    /// A trust may have been removed while the issuer was answering.
    func verify(token: String, accountID: UUID, on db: any Database, logger: Logger) async -> UUID? {
        guard
            case .accepted(let trustID) = try? await verifyWithReason(
                token: token, accountID: accountID, on: db, logger: logger)
        else { return nil }
        return trustID
    }

    /// Only stable, bounded categories leave the verifier; token data never does.
    func verifyWithReason(
        token: String, accountID: UUID, on db: any Database, logger: Logger
    ) async throws -> VerificationResult {
        do {
            return .accepted(try await match(token, accountID: accountID, on: db))
        } catch {
            // JWT and HTTP library errors can include input. Log only our own categories.
            let reason = (error as? Refusal)?.rawValue ?? (error is any DatabaseError ? "database" : "malformed")
            logger.notice("Outside OIDC token refused", metadata: ["reason": .string(reason)])
            if error is any DatabaseError { throw error }
            return .refused(reason)
        }
    }

    private struct IssuerHint: Decodable { let iss: String }

    private func match(_ token: String, accountID: UUID, on db: any Database) async throws -> UUID {
        guard token.utf8.count <= 64 * 1024 else { throw Refusal.malformed }
        let parts = token.split(separator: ".", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[2].isEmpty else { throw Refusal.malformed }
        let header = try JSONDecoder().decode(
            IDTokenHeader.self, from: OIDCValidation.decodeBase64URLSafe(String(parts[0])))
        do {
            try OIDCTokenVerification.requireAllowedAlgorithm(header)
        } catch {
            throw Refusal.algorithm
        }
        let hint = try JSONDecoder().decode(
            IssuerHint.self, from: OIDCValidation.decodeBase64URLSafe(String(parts[1])))
        let trusts = try await ServiceAccountOIDCTrust.query(on: db)
            .filter(\.$serviceAccount.$id == accountID).sort(\.$name).all()
            .filter { $0.issuer.utf8.elementsEqual(hint.iss.utf8) }
        guard let issuer = trusts.first?.issuer else { throw Refusal.untrustedIssuer }

        let verifiers = try await keys.verifiers(for: issuer, kid: header.kid)
        let claims: Claims
        do {
            claims = try await verifiers.keys.verify(token, as: Claims.self)
        } catch {
            throw Refusal.signatureOrClaims
        }
        guard claims.iss.utf8.elementsEqual(issuer.utf8) else { throw Refusal.untrustedIssuer }
        let time = now().timeIntervalSince1970
        let skew: TimeInterval = 30
        guard claims.exp > time - skew, claims.exp > claims.iat, claims.exp > claims.nbf else {
            throw Refusal.expired
        }
        guard claims.iat <= time + skew, claims.nbf <= time + skew else { throw Refusal.premature }

        // A token can match more than one trust. Check every condition on the
        // same row, never a subject from one row and an audience from another.
        let subjects = trusts.filter { $0.subject.utf8.elementsEqual(claims.sub.utf8) }
        guard !subjects.isEmpty else { throw Refusal.subject }
        let audiences = subjects.filter { trust in
            claims.aud.values.contains { $0.utf8.elementsEqual(trust.audience.utf8) }
        }
        guard !audiences.isEmpty else { throw Refusal.audience }
        for trust in audiences {
            if trust.claims.allSatisfy({ key, value in
                claims.strings[Data(key.utf8)]?.utf8.elementsEqual(value.utf8) == true
            }) {
                return try trust.requireID()
            }
        }
        throw Refusal.extraClaim
    }

    /// Decode top-level strings only for extra conditions. Ignore unrelated
    /// objects and arrays, and never coerce a number or boolean into a string.
    private struct Claims: JWTPayload {
        let iss: String
        let sub: String
        let aud: OIDCAudienceClaim
        let exp: Double
        let nbf: Double
        let iat: Double
        let strings: [Data: String]

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: BasicCodingKey.self)
            iss = try fields.decode(String.self, forKey: .key("iss"))
            sub = try fields.decode(String.self, forKey: .key("sub"))
            aud = try fields.decode(OIDCAudienceClaim.self, forKey: .key("aud"))
            exp = try fields.decode(Double.self, forKey: .key("exp"))
            nbf = try fields.decode(Double.self, forKey: .key("nbf"))
            iat = try fields.decode(Double.self, forKey: .key("iat"))
            var values: [Data: String] = [:]
            for key in fields.allKeys {
                values[Data(key.stringValue.utf8)] = try? fields.decode(String.self, forKey: key)
            }
            strings = values
        }

        // The exchange checks claims after signature verification, with its clock and trust.
        func verify(using algorithm: some JWTAlgorithm) async throws {}
    }
}

private enum Refusal: String, Error {
    case malformed, algorithm, untrustedIssuer, discovery, unavailable, unknownKey, signatureOrClaims
    case expired, premature, subject, audience, extraClaim
}

/// One refresh per issuer in flight. A slow issuer suspends its own waiters
/// while cached keys and requests to other issuers remain available.
private actor IssuerKeys {
    let client: GuardedHTTPClient
    let configuration: ControlPlaneConfiguration
    let now: @Sendable () -> Date

    init(client: GuardedHTTPClient, configuration: ControlPlaneConfiguration, now: @escaping @Sendable () -> Date) {
        self.client = client
        self.configuration = configuration
        self.now = now
    }

    private struct Entry {
        var cached: OIDCTokenVerifiers?
        var fetchedAt = Date.distantPast
        var retryAfter = Date.distantPast
        var refreshing: Task<OIDCTokenVerifiers, any Error>?
    }

    private let refreshInterval: TimeInterval = 300
    private let maxAge: TimeInterval = 900
    private let cooldown: TimeInterval = 10
    private var entries: [String: Entry] = [:]

    func verifiers(for issuer: String, kid: String?) async throws -> OIDCTokenVerifiers {
        var entry = entries[issuer] ?? Entry()
        let time = now()
        let unknown = kid.map { entry.cached?.knownKeyIDs.contains($0) == false } ?? false
        let stale = time.timeIntervalSince(entry.fetchedAt) >= refreshInterval
        if let cached = entry.cached, !stale && !unknown { return cached }

        let result: OIDCTokenVerifiers
        if let task = entry.refreshing {
            result = try await task.value
        } else if time < entry.retryAfter {
            guard let cached = entry.cached, time.timeIntervalSince(entry.fetchedAt) < maxAge else {
                throw Refusal.unavailable
            }
            result = cached
        } else {
            // Bound memory even when accounts continually replace their trusts.
            if entries[issuer] == nil, entries.count >= 256 {
                guard
                    let oldest = entries.filter({ $0.value.refreshing == nil })
                        .min(by: { $0.value.fetchedAt < $1.value.fetchedAt })
                else { throw Refusal.unavailable }
                entries.removeValue(forKey: oldest.key)
            }
            let task = Task { try await self.refresh(issuer, unknown: unknown) }
            entry.refreshing = task
            entries[issuer] = entry
            result = try await task.value
        }
        // JWTKit otherwise falls back to the default key for an unknown kid.
        if let kid, !result.knownKeyIDs.contains(kid) { throw Refusal.unknownKey }
        return result
    }

    private func refresh(_ issuer: String, unknown: Bool) async throws -> OIDCTokenVerifiers {
        defer { entries[issuer]?.refreshing = nil }
        do {
            let result = try await fetch(issuer)
            entries[issuer]?.cached = result
            entries[issuer]?.fetchedAt = now()
            entries[issuer]?.retryAfter = unknown ? now().addingTimeInterval(cooldown) : .distantPast
            return result
        } catch {
            entries[issuer]?.retryAfter = now().addingTimeInterval(cooldown)
            // A conflicting issuer is a hard refusal even during the grace period.
            if error as? Refusal == .discovery {
                entries[issuer]?.cached = nil
                throw Refusal.discovery
            }
            guard let entry = entries[issuer], let cached = entry.cached,
                now().timeIntervalSince(entry.fetchedAt) < maxAge
            else { throw Refusal.unavailable }
            return cached
        }
    }

    private struct Discovery: Decodable {
        let issuer: String
        let jwksURI: String

        enum CodingKeys: String, CodingKey {
            case issuer
            case jwksURI = "jwks_uri"
        }
    }

    private func fetch(_ issuer: String) async throws -> OIDCTokenVerifiers {
        let base = issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer
        let discoveryURL = base + "/.well-known/openid-configuration"
        try OIDCValidation.validateAllowedFetchURL(discoveryURL, label: "Discovery", configuration: configuration)
        let document = try await get(discoveryURL)
        let discovery = try JSONDecoder().decode(Discovery.self, from: document)
        guard discovery.issuer.utf8.elementsEqual(issuer.utf8),
            let url = URL(string: discovery.jwksURI, encodingInvalidCharacters: false),
            let host = url.host, url.user == nil, url.password == nil, url.fragment == nil
        else { throw Refusal.discovery }
        // Like SSO, delegate only the key endpoint named by this discovery document.
        try OIDCValidation.validateAllowedFetchURL(
            discovery.jwksURI, label: "JWKS", perProviderHosts: [host], configuration: configuration)
        let jwks = try await get(discovery.jwksURI)
        return try await OIDCTokenVerification.makeVerifiers(jwksJSON: jwks)
    }

    private func get(_ url: String) async throws -> Data {
        let response = try await client.send(
            ClientRequest(method: .GET, url: URI(string: url), headers: [:], body: nil, timeout: .seconds(5)))
        guard response.status == .ok, let body = response.body, body.readableBytes <= 1024 * 1024 else {
            throw Refusal.unavailable
        }
        return Data(buffer: body)
    }
}

extension Application {
    private struct ExternalOIDCKey: StorageKey, LockKey {
        typealias Value = ExternalOIDCVerifier
    }

    var externalOIDCVerifier: ExternalOIDCVerifier {
        get {
            lazyService(ExternalOIDCKey.self) {
                ExternalOIDCVerifier(client: guardedHTTPClient, configuration: controlPlaneConfiguration)
            }
        }
        set { setService(ExternalOIDCKey.self, to: newValue) }
    }
}
