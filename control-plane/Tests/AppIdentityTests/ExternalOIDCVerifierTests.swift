import AppTestSupport
import Crypto
import Fluent
import Foundation
import JWT
import NIOConcurrencyHelpers
import NIOSSL
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Outside OIDC issuers", .postgresFixture)
struct ExternalOIDCVerifierTests {
    private struct Token: JWTPayload {
        var iss: String
        var sub = "repo:org/repo:environment:prod"
        var aud: OIDCAudienceClaim = .init(values: ["other", "strato"])
        var exp: Double? = 5000
        var iat: Double? = 900
        var nbf: Double? = 900
        var repository_id: String? = "123"
        var ref: String? = "main"
        func verify(using algorithm: some JWTAlgorithm) async throws {}
    }

    private struct Signer: Sendable {
        let id: String
        let key = P256.Signing.PrivateKey()

        func jwks() throws -> Data {
            try #require(JWTAuthorityJWK.makeJWKS(authorities: [(id, key.publicKey.derRepresentation)]))
        }

        func sign(_ claims: Token) async throws -> String {
            let keys = JWTKeyCollection()
            let kid = JWKIdentifier(string: id)
            try await keys.add(ecdsa: ECDSA.PrivateKey<P256>(pem: key.pemRepresentation), kid: kid)
            return try await keys.sign(claims, kid: kid)
        }
    }

    private struct State {
        var time = 1000.0
        var issuer = ""
        var discoveryHits = 0
        var keyHits = 0
        var offlineHits = 0
        var mismatch = false
        var down = false
        var jwks: Data
    }

    private struct Fixture {
        let app: Application
        let state: NIOLockedValueBox<State>
        let verifier: ExternalOIDCVerifier
        let signer: Signer
        let accountID: UUID
        let trustID: UUID
        let adminToken: String

        var token: Token { Token(iss: state.withLockedValue { $0.issuer }) }

        func verify(_ jwt: String, for account: UUID? = nil) async throws -> ExternalOIDCVerifier.VerificationResult {
            try await verifier.verify(token: jwt, accountID: account ?? accountID, on: app.db, logger: app.logger)
        }

        func exchange(
            _ jwt: String, accountID: UUID? = nil, proof: String? = nil, asForm: Bool = false,
            extra: [String: String] = [:]
        ) async throws -> (HTTPStatus, ByteBuffer) {
            var body: [String: String] = [
                "grant_type": OAuthController.tokenExchangeGrantType,
                "service_account_id": (accountID ?? self.accountID).uuidString,
                "subject_token": jwt,
                "subject_token_type": OAuthController.jwtTokenType,
            ]
            body.merge(extra) { _, new in new }
            var answer: (HTTPStatus, ByteBuffer)?
            try await app.test(.POST, "/oauth/token") { req in
                try req.content.encode(body, as: asForm ? .urlEncodedForm : .json)
                if let proof { req.headers.replaceOrAdd(name: "DPoP", value: proof) }
            } afterResponse: { response in
                answer = (response.status, response.body)
            }
            return try #require(answer)
        }
    }

    /// Exercise discovery and key retrieval through the production guarded
    /// client. Only the test CA and the pinned loopback address are local.
    private func withIssuer(_ test: (Fixture) async throws -> Void) async throws {
        let signer = Signer(id: "one")
        let state = NIOLockedValueBox(State(jwks: try signer.jwks()))
        let certificate = try TestCertificate(for: ["localhost"])
        let origin = try await Application.make(.testing)
        origin.http.server.configuration.tlsConfiguration = .makeServerConfiguration(
            certificateChain: try NIOSSLCertificate.fromPEMBytes(Array(certificate.chain.utf8)).map {
                .certificate($0)
            },
            privateKey: .privateKey(try NIOSSLPrivateKey(bytes: Array(certificate.privateKey.utf8), format: .pem)))
        origin.get("ci", ".well-known", "openid-configuration") { _ -> [String: String] in
            try state.withLockedValue { value in
                value.discoveryHits += 1
                if value.down { throw Abort(.serviceUnavailable) }
                return [
                    "issuer": value.issuer + (value.mismatch ? "/" : ""),
                    "jwks_uri": value.issuer + "/keys",
                ]
            }
        }
        origin.get("offline", ".well-known", "openid-configuration") { _ -> HTTPStatus in
            state.withLockedValue { $0.offlineHits += 1 }
            return .serviceUnavailable
        }
        origin.get("ci", "keys") { _ -> Response in
            state.withLockedValue { value in
                value.keyHits += 1
                return Response(status: .ok, body: .init(data: value.jwks))
            }
        }
        do {
            try await origin.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(origin.http.server.shared.localAddress?.port)
            let issuer = "https://localhost:\(port)/ci"
            state.withLockedValue { $0.issuer = issuer }
            try await withProjectApp(
                prefix: "outside",
                configureApp: { app in
                    var environment = ProcessInfo.processInfo.environment
                    environment["OIDC_DISCOVERY_ALLOWED_HOSTS"] = "localhost"
                    try await configure(app, environmentVariables: environment)
                }
            ) { app, _, fixture in
                let config = app.controlPlaneConfiguration
                var tls = TLSConfiguration.makeClientConfiguration()
                tls.trustRoots = .certificates([
                    try NIOSSLCertificate(bytes: Array(certificate.authority.utf8), format: .pem)
                ])
                let client = GuardedHTTPClient(app: app, validator: { _ in ["127.0.0.1"] }, tlsConfiguration: tls)
                let verifier = ExternalOIDCVerifier(
                    client: client, configuration: config,
                    now: { Date(timeIntervalSince1970: state.withLockedValue { $0.time }) })
                app.externalOIDCVerifier = verifier
                let account = ServiceAccount(name: "ci", projectID: try fixture.project.requireID())
                try await account.save(on: app.db)
                let id = try account.requireID()
                let body = ServiceAccountController.CreateOIDCTrustRequest(
                    name: "prod", issuer: issuer, subject: Token(iss: issuer).sub,
                    audience: "strato", claims: ["repository_id": "123", "ref": "main"])
                let trust = try body.trust(
                    accountID: id, creator: .user(fixture.user.requireID()), configuration: config)
                try await trust.create(on: app.db)
                try await test(
                    Fixture(
                        app: app, state: state, verifier: verifier, signer: signer,
                        accountID: id, trustID: trust.requireID(), adminToken: fixture.token))
            }
        } catch {
            await origin.server.shutdown()
            try await origin.asyncShutdown()
            throw error
        }
        await origin.server.shutdown()
        try await origin.asyncShutdown()
    }

    @Test("Only an allowed algorithm and an issuer trusted by the requested account can cause a fetch")
    func issuerSelection() async throws {
        try await withIssuer { f in
            let good = try await f.signer.sign(f.token)
            #expect(try await f.verify(good, for: UUID()) == .refused("untrustedIssuer"))
            var other = f.token
            other.iss += "/"
            #expect(try await f.verify(f.signer.sign(other)) == .refused("untrustedIssuer"))
            for alg in ["none", "HS256"] {
                let unsigned = TestTokens.unsigned(header: ["alg": alg], claims: ["iss": f.token.iss])
                #expect(try await f.verify(unsigned) == .refused("algorithm"))
            }
            #expect(f.state.withLockedValue { $0.discoveryHits } == 0)
            f.state.withLockedValue { $0.mismatch = true }
            #expect(try await f.verify(good) == .refused("discovery"))
            #expect(f.state.withLockedValue { $0.discoveryHits } == 1)
            #expect(f.state.withLockedValue { $0.keyHits } == 0)
        }
    }

    @Test("Every identity and time condition must match the signed token")
    func exactClaims() async throws {
        try await withIssuer { f in
            let good = try await f.signer.sign(f.token)
            #expect(try await f.verify(good) == .accepted(f.trustID))
            let wrongKey = try await Signer(id: "one").sign(f.token)
            #expect(try await f.verify(wrongKey) == .refused("signatureOrClaims"))
            let changes: [(reason: String, change: (inout Token) -> Void)] = [
                ("subject", { $0.sub += "2" }), ("audience", { $0.aud = "other" }),
                ("extraClaim", { $0.ref = "Main" }), ("extraClaim", { $0.ref = nil }),
                ("extraClaim", { $0.repository_id = "124" }), ("extraClaim", { $0.repository_id = nil }),
                ("expired", { $0.exp = 969 }), ("premature", { $0.nbf = 1031 }), ("premature", { $0.iat = 1031 }),
                ("signatureOrClaims", { $0.exp = nil }), ("signatureOrClaims", { $0.nbf = nil }),
                ("signatureOrClaims", { $0.iat = nil }),
            ]
            for (reason, change) in changes {
                var bad = f.token
                change(&bad)
                let signed = try await f.signer.sign(bad)
                #expect(try await f.verify(signed) == .refused(reason))
            }
            var skew = f.token
            skew.aud = "strato"
            skew.nbf = 1029
            #expect(try await f.verify(f.signer.sign(skew)) == .accepted(f.trustID))
            #expect(f.state.withLockedValue { $0.keyHits } == 1)
            try await ServiceAccountOIDCTrust.query(on: f.app.db).filter(\.$id == f.trustID).delete()
            #expect(try await f.verify(good) == .refused("untrustedIssuer"))
        }
    }

    @Test("Concurrent requests share discovery and an unavailable issuer cannot reuse another issuer's keys")
    func isolation() async throws {
        try await withIssuer { f in
            let good = try await f.signer.sign(f.token)
            try await withThrowingTaskGroup(of: ExternalOIDCVerifier.VerificationResult.self) { group in
                for _ in 0..<6 {
                    group.addTask { try await f.verify(good) }
                }
                for try await match in group { #expect(match == .accepted(f.trustID)) }
            }
            #expect(f.state.withLockedValue { $0.discoveryHits } == 1)
            #expect(f.state.withLockedValue { $0.keyHits } == 1)

            var other = f.token
            other.iss = other.iss.replacingOccurrences(of: "/ci", with: "/offline")
            let config = try await ControlPlaneConfiguration.load(
                environmentVariables: ["OIDC_DISCOVERY_ALLOWED_HOSTS": "localhost"], for: .testing)
            let body = ServiceAccountController.CreateOIDCTrustRequest(
                name: "other", issuer: other.iss, subject: other.sub, audience: "strato")
            let trust = try body.trust(accountID: f.accountID, creator: .user(UUID()), configuration: config)
            try await trust.create(on: f.app.db)
            let unavailable = try await f.signer.sign(other)
            #expect(try await f.verify(unavailable) == .refused("unavailable"))
            #expect(try await f.verify(unavailable) == .refused("unavailable"))
            #expect(f.state.withLockedValue { $0.offlineHits } == 1)
            #expect(try await f.verify(good) == .accepted(f.trustID))
            #expect(f.state.withLockedValue { $0.discoveryHits } == 1)
        }
    }

    @Test("Rotation refreshes once, unknown keys are throttled and stale keys have a bounded lifetime")
    func rotation() async throws {
        try await withIssuer { f in
            let original = try await f.signer.sign(f.token)
            #expect(try await f.verify(original) == .accepted(f.trustID))
            let rotated = Signer(id: "two")
            let fresh = try await rotated.sign(f.token)
            try f.state.withLockedValue { $0.jwks = try rotated.jwks() }
            #expect(try await f.verify(fresh) == .accepted(f.trustID))
            #expect(try await f.verify(original) == .refused("unknownKey"))
            for index in 1...3 {
                let unknown = try await Signer(id: "other-\(index)").sign(f.token)
                #expect(try await f.verify(unknown) == .refused("unknownKey"))
            }
            #expect(f.state.withLockedValue { $0.keyHits } == 2)
            f.state.withLockedValue { $0.time += 301 }
            #expect(try await f.verify(fresh) == .accepted(f.trustID))
            #expect(f.state.withLockedValue { $0.keyHits } == 3)
            f.state.withLockedValue {
                $0.time += 301; $0.down = true
            }
            #expect(try await f.verify(fresh) == .accepted(f.trustID))
            #expect(try await f.verify(fresh) == .accepted(f.trustID))
            #expect(f.state.withLockedValue { $0.discoveryHits } == 4)
            f.state.withLockedValue { $0.time += 600 }
            #expect(try await f.verify(fresh) == .refused("unavailable"))
            #expect(try await f.verify(fresh) == .refused("unavailable"))
            #expect(f.state.withLockedValue { $0.discoveryHits } == 5)
        }
    }

    @Test("Exchange issues independent short-lived service tokens and records trust use")
    func exchange() async throws {
        try await withIssuer { f in
            let jwt = try await f.signer.sign(f.token)
            let first = try await f.exchange(jwt)
            #expect(first.0 == .ok)
            let issued = try JSONDecoder().decode(OutsideTokenExchangeResponse.self, from: first.1)
            #expect(issued.accessToken.hasPrefix("sat_"))
            #expect(issued.issuedTokenType == OAuthController.accessTokenType)
            #expect(issued.tokenType == "Bearer")
            #expect(issued.expiresIn == 3600)
            let json = try #require(JSONSerialization.jsonObject(with: Data(buffer: first.1)) as? [String: Any])
            #expect(json["refresh_token"] == nil)
            let row = try #require(
                try await ServiceAccountAccessToken.query(on: f.app.db)
                    .filter(\.$tokenHash == ServiceAccountAccessToken.hash(issued.accessToken)).first())
            #expect(row.$serviceAccount.id == f.accountID)
            #expect(row.$trust.id == f.trustID)
            #expect(row.expiresAt.timeIntervalSinceNow > 3500)
            #expect(try await ServiceAccountOIDCTrust.find(f.trustID, on: f.app.db)?.lastUsedAt != nil)
            let signIns = try await AuditEvent.query(on: f.app.db)
                .filter(\.$eventType == AuditEventType.oidcServiceAccountSignIn.rawValue).all()
            #expect(signIns.count == 1)
            #expect(signIns.first?.resourceID == f.accountID.uuidString)
            #expect(signIns.first?.organizationID != nil)
            let second = try await f.exchange(
                jwt, asForm: true, extra: ["subject_token_type": OAuthController.idTokenType])
            #expect(second.0 == .ok)
            #expect(
                try JSONDecoder().decode(OutsideTokenExchangeResponse.self, from: second.1).accessToken
                    != issued.accessToken)
        }
    }

    @Test("A local HTTPS issuer can sign in through the API and removal refuses its token")
    func localIssuerEndToEnd() async throws {
        try await withIssuer { f in
            let path = "/api/service-accounts/\(f.accountID)/oidc-trusts"
            try await ServiceAccountOIDCTrust.query(on: f.app.db).filter(\.$id == f.trustID).delete()
            let account = try #require(try await ServiceAccount.find(f.accountID, on: f.app.db))
            try await RoleBindingService.grant(
                principalType: .serviceAccount, principalID: f.accountID, role: .viewer,
                nodeType: .project, nodeID: account.$project.id, createdBy: nil, on: f.app.db)
            var trustID: UUID?
            try await f.app.test(.POST, path) { req in
                req.headers.bearerAuthorization = .init(token: f.adminToken)
                try req.content.encode(
                    ServiceAccountController.CreateOIDCTrustRequest(
                        name: "local-ci", issuer: f.token.iss, subject: f.token.sub,
                        audience: "strato", claims: ["repository_id": "123", "ref": "main"]))
            } afterResponse: { res in
                #expect(res.status == .created)
                trustID = try res.content.decode(ServiceAccountController.OIDCTrustResponse.self).id
            }
            let jwt = try await f.signer.sign(f.token)
            let answer = try await f.exchange(jwt)
            #expect(answer.0 == .ok)
            let issued = try JSONDecoder().decode(OutsideTokenExchangeResponse.self, from: answer.1)
            try await f.app.test(.GET, "/api/projects") { req in
                req.headers.bearerAuthorization = .init(token: issued.accessToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            let id = try #require(trustID)
            try await f.app.test(.DELETE, "\(path)/\(id)") { req in
                req.headers.bearerAuthorization = .init(token: f.adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            try await f.app.test(.GET, "/api/projects") { req in
                req.headers.bearerAuthorization = .init(token: issued.accessToken)
            } afterResponse: { res in
                #expect(res.status == .unauthorized)
            }
            let refused = try await f.exchange(jwt)
            #expect(refused.0 == .badRequest)
            #expect(try JSONDecoder().decode(OAuthErrorResponse.self, from: refused.1).error == "invalid_grant")
            #expect(f.state.withLockedValue { $0.discoveryHits } == 1)
        }
    }

    @Test("API exchange still follows the configured audience when a token names object storage")
    func storageAudience() async throws {
        try await withIssuer { f in
            var token = f.token
            token.aud = .init(values: ["strato", "strato-object-storage"])
            let mixed = try await f.exchange(try await f.signer.sign(token))
            #expect(mixed.0 == .ok)

            token.aud = "strato-object-storage"
            let storageOnly = try await f.signer.sign(token)
            let mismatch = try await f.exchange(storageOnly)
            #expect(mismatch.0 == .badRequest)
            #expect(try JSONDecoder().decode(OAuthErrorResponse.self, from: mismatch.1).error == "invalid_grant")

            // An explicit API trust may already use this audience. It grants no S3 role.
            try await ServiceAccountOIDCTrust.query(on: f.app.db).filter(\.$id == f.trustID)
                .set(\.$audience, to: "strato-object-storage").update()
            let matching = try await f.exchange(storageOnly)
            #expect(matching.0 == .ok)
        }
    }

    @Test("Unknown accounts and every failed trust match give the same OAuth error")
    func exchangeRefusals() async throws {
        try await withIssuer { f in
            let jwt = try await f.signer.sign(f.token)
            let unknown = try await f.exchange(jwt, accountID: UUID())
            var wrongSubject = f.token
            wrongSubject.sub += ":other"
            let mismatch = try await f.exchange(try await f.signer.sign(wrongSubject))
            #expect(unknown.0 == .badRequest)
            #expect(mismatch.0 == .badRequest)
            let expected = try JSONDecoder().decode(OAuthErrorResponse.self, from: unknown.1)
            let mismatched = try JSONDecoder().decode(OAuthErrorResponse.self, from: mismatch.1)
            #expect(expected.error == "invalid_grant")
            #expect(mismatched.error == expected.error)
            #expect(mismatched.errorDescription == expected.errorDescription)
            let unsupported = try await f.exchange(jwt, extra: ["actor_token": "unused"])
            #expect(unsupported.0 == .badRequest)
            #expect(try JSONDecoder().decode(OAuthErrorResponse.self, from: unsupported.1).error == "invalid_request")
            try await ServiceAccountOIDCTrust.query(on: f.app.db).filter(\.$id == f.trustID).delete()
            let removed = try await f.exchange(jwt)
            let removedError = try JSONDecoder().decode(OAuthErrorResponse.self, from: removed.1)
            #expect(removedError.error == expected.error)
            #expect(removedError.errorDescription == expected.errorDescription)
        }
    }

    @Test("A DPoP proof binds only the token minted by that exchange")
    func exchangeDPoP() async throws {
        try await withIssuer { f in
            let client = KeyHolder()
            let jwt = try await f.signer.sign(f.token)
            let answer = try await f.exchange(jwt, proof: client.proof(.POST, "/oauth/token"))
            #expect(answer.0 == .ok)
            let issued = try JSONDecoder().decode(OutsideTokenExchangeResponse.self, from: answer.1)
            #expect(issued.tokenType == "DPoP")
            let row = try #require(
                try await ServiceAccountAccessToken.query(on: f.app.db)
                    .filter(\.$tokenHash == ServiceAccountAccessToken.hash(issued.accessToken)).first())
            #expect(row.dpopBinding != nil)
            try await f.app.test(.POST, "/oauth/revoke") { req in
                try req.content.encode(["token": issued.accessToken], as: .urlEncodedForm)
            } afterResponse: { response in
                #expect(response.status == .badRequest)
                let error = try? response.content.decode(OAuthErrorResponse.self)
                #expect(error?.error == "invalid_dpop_proof")
            }
            try await f.app.test(.POST, "/oauth/revoke") { req in
                try req.content.encode(["token": issued.accessToken], as: .urlEncodedForm)
                req.headers.replaceOrAdd(name: "DPoP", value: try client.proof(.POST, "/oauth/revoke"))
            } afterResponse: { response in
                #expect(response.status == .ok)
                #expect(response.headers.first(name: "X-Strato-Service-Account-Revoke") == "supported")
            }
            let revoked = try await ServiceAccountAccessToken.query(on: f.app.db)
                .filter(\.$tokenHash == ServiceAccountAccessToken.hash(issued.accessToken)).first()
            #expect(revoked == nil)
        }
    }

    @Test("Exchange attempts are bounded by address and account without locking out another account")
    func exchangeRateLimit() async throws {
        try await withIssuer { f in
            var config = RateLimitConfig.fromConfiguration(f.app.controlPlaneConfiguration)
            config.enabled = true
            config.oidcExchangeAccountLimit = 2
            config.oidcExchangeAddressLimit = 10
            f.app.outsideOIDCExchangeRateLimiter = OutsideOIDCExchangeRateLimiter(
                config: config, backend: RateLimitBackend(fallbackStore: InMemoryRateLimitStore()))
            for _ in 0..<2 {
                let answer = try await f.exchange("invalid")
                #expect(answer.0 == .badRequest)
            }
            let throttled = try await f.exchange("invalid")
            #expect(throttled.0 == .tooManyRequests)
            let differentAccount = try await f.exchange("invalid", accountID: UUID())
            #expect(differentAccount.0 == .badRequest)
        }
    }
}
