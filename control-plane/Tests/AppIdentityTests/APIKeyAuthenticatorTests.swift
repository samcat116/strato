import Testing
import Vapor
import VaporTesting
import Fluent
import AppTestSupport
@testable import App

@Suite("APIKeyAuthenticator Tests", .serialized, .postgresFixture)
struct APIKeyAuthenticatorTests {

    // MARK: - Test Helpers

    func createTestUser(on db: Database) async throws -> User {
        let user = User(
            username: "testuser",
            email: "test@example.com",
            displayName: "Test User"
        )
        try await user.save(on: db)
        return user
    }

    func createTestAPIKey(
        for user: User,
        on db: Database,
        isActive: Bool = true,
        expiresAt: Date? = nil,
        restriction: CredentialRestriction = .unrestricted
    ) async throws -> (APIKey, String) {
        let fullKey = APIKey.generateAPIKey()
        let hashedKey = APIKey.hashAPIKey(fullKey)
        let prefix = String(fullKey.prefix(8))

        let apiKey = APIKey(
            userID: try user.requireID(),
            name: "Test API Key",
            keyHash: hashedKey,
            keyPrefix: prefix,
            restriction: restriction,
            isActive: isActive,
            expiresAt: expiresAt
        )
        try await apiKey.save(on: db)
        return (apiKey, fullKey)
    }

    // MARK: - Basic Authentication Tests

    /// Everything that isn't a live key of a user gets the same answer.
    @Test("Only an active, unexpired API key signs in, and the request knows which key it was")
    func testKeyStates() async throws {
        try await withTestApp { app in
            let user = try await createTestUser(on: app.db)
            let (_, active) = try await createTestAPIKey(for: user, on: app.db)
            let (_, lasting) = try await createTestAPIKey(
                for: user, on: app.db, expiresAt: Date().addingTimeInterval(86400))
            let (_, inactive) = try await createTestAPIKey(for: user, on: app.db, isActive: false)
            let (_, expired) = try await createTestAPIKey(
                for: user, on: app.db, expiresAt: Date().addingTimeInterval(-86400))

            app.routes.all.removeAll()
            // Ad-hoc routes outside the production classification; declare them so
            // the default-deny middleware treats them as login-gated (#482).
            app.testOnlyLoginRoutePrefixes = ["/test"]
            app.get("test") { req -> String in
                guard let storedKey = req.apiKey else {
                    throw Abort(.internalServerError, reason: "API key not stored")
                }
                let authUser = try req.auth.require(User.self)
                return "\(storedKey.name):\(authUser.username):\(authUser.email)"
            }

            let cases: [(name: String, token: String?, status: HTTPStatus)] = [
                ("active", active, .ok),
                ("expires tomorrow", lasting, .ok),
                ("inactive", inactive, .unauthorized),
                ("expired", expired, .unauthorized),
                ("unknown", "sk_invalid_key_1234567890", .unauthorized),
                ("not an API key", "other_token_format", .unauthorized),
                ("none", nil, .unauthorized),
            ]
            for (name, token, status) in cases {
                try await app.test(.GET, "/test") { req in
                    if let token { req.headers.bearerAuthorization = BearerAuthorization(token: token) }
                } afterResponse: { res async in
                    #expect(res.status == status, "\(name)")
                    if status == .ok {
                        #expect(res.body.string == "Test API Key:testuser:test@example.com", "\(name)")
                    }
                }
            }
        }
    }

    @Test("API-key authentication does not create a browser session")
    func testAPIKeyDoesNotCreateSession() async throws {
        let app = try await Application.makeForTesting()

        try await configure(app)

        let user = try await createTestUser(on: app.db)
        let (_, fullKey) = try await createTestAPIKey(for: user, on: app.db)

        app.routes.all.removeAll()
        app.testOnlyLoginRoutePrefixes = ["/test"]
        app.get("test", "api-key-session-isolation") { req -> String in
            try req.auth.require(User.self).username
        }

        try await app.test(
            .GET, "/test/api-key-session-isolation",
            beforeRequest: { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fullKey)
            }
        ) { res async in
            #expect(res.status == .ok)
            #expect(res.body.string == "testuser")
            // Before STR-206, SessionAuthenticator wrapped bearer auth and
            // promoted this user into a new Valkey-backed browser session.
            #expect(res.headers.setCookie?["vapor-session"] == nil)
        }

        try await app.shutdownForTesting()
    }

    // MARK: - Credential restriction backstop (STR-115)

    /// Registers a read (GET) and a write (POST) route behind the bearer
    /// authenticator + restriction middleware, mirroring the production
    /// pipeline. The routes are declared as test-only login routes, so they
    /// classify as `.loginOnly` — the class the backstop exists for, since no
    /// evaluator decision is made there.
    private func registerScopedRoutes(on app: Application) {
        app.routes.all.removeAll()
        // Ad-hoc routes outside the production classification; declare them so
        // the default-deny middleware treats them as login-gated (#482).
        app.testOnlyLoginRoutePrefixes = ["/test", "/resource"]
        let protected = app.grouped(
            BearerAuthorizationHeaderAuthenticator(),
            CredentialRestrictionMiddleware()
        )
        protected.get("resource") { _ in "read-ok" }
        protected.post("resource") { _ in "write-ok" }
    }

    /// An explicitly restricted key is refused the identity plane whatever its
    /// action list says: minting a wider successor is the escalation the
    /// backstop exists for. `OAuthDeviceFlowTests` covers CLI sessions, whose
    /// restriction hangs off the request in the same way.
    @Test("A restricted key reads but can't change the identity plane, an unrestricted one does both")
    func testRestrictionBackstop() async throws {
        try await withTestApp { app in
            let user = try await createTestUser(on: app.db)
            registerScopedRoutes(on: app)

            let actionRestricted = try CredentialRestriction.validated(
                actions: ["vm:*"], nodeType: nil, nodeID: nil)
            let cases: [(name: String, restriction: CredentialRestriction, write: HTTPStatus)] = [
                ("read-only", .readOnly, .forbidden),
                ("vm:*", actionRestricted, .forbidden),
                ("unrestricted", .unrestricted, .ok),
            ]
            for (name, restriction, write) in cases {
                let (_, fullKey) = try await createTestAPIKey(for: user, on: app.db, restriction: restriction)
                #expect(try await app.send(.GET, "/resource", token: fullKey).status == .ok, "\(name)")
                #expect(try await app.send(.POST, "/resource", token: fullKey).status == write, "\(name)")
            }
        }
    }

    @Test("A restriction denial outside the evaluator writes a credential_restricted decision row")
    func testScopeDenialRecorded() async throws {
        let app = try await Application.makeForTesting()
        try await configure(app)
        // Enable decision-row recording (off by default under .testing), after
        // configure resets the config and before the recorder is lazily built.
        app.iamDecisionLogConfig.recordDecisions = true

        let user = try await createTestUser(on: app.db)
        let (apiKey, fullKey) = try await createTestAPIKey(
            for: user, on: app.db, restriction: .readOnly)
        registerScopedRoutes(on: app)

        try await app.test(
            .POST, "/resource",
            beforeRequest: { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fullKey)
            }
        ) { res async in
            #expect(res.status == .forbidden)
        }

        // Identity-plane routes make no evaluator decision, so this refusal has
        // no Cedar verdict behind it and would otherwise be an authorization
        // denial the decision log cannot explain (STR-116). The row names the
        // principal, the credential in its own columns, and which surface
        // refused. Filter to the credential_restricted rows rather than assert
        // on the whole table, so another middleware recording something on this
        // request doesn't turn this into a flake.
        await app.iamDecisionRecorder.flush()
        let entries = try await IAMDecisionLog.query(on: app.db)
            .filter(\.$decision == "credential_restricted")
            .all()
        #expect(entries.count == 1)
        let entry = try #require(entries.first)
        let userID = try user.requireID()
        let apiKeyID = try apiKey.requireID()
        #expect(entry.subject == userID.uuidString)
        #expect(entry.action == nil)
        #expect(entry.nodeType == nil)
        #expect(entry.nodeID == nil)
        #expect(entry.tier == "credential")
        #expect(entry.credentialType == "api_key")
        #expect(entry.credentialID == apiKeyID)
        #expect(entry.path == "/resource")
        #expect(entry.method == "POST")

        try await app.shutdownForTesting()
    }

    // MARK: - Hash Function Tests

    @Test("APIKey.hashAPIKey produces valid SHA256 hash")
    func testHashFormat() {
        let key = "sk_test_1234567890"
        let hash = APIKey.hashAPIKey(key)

        // SHA256 hash should be 64 hexadecimal characters
        #expect(hash.count == 64)

        // Should only contain hexadecimal characters
        let hexCharacters = CharacterSet(charactersIn: "0123456789abcdef")
        let hashCharacters = CharacterSet(charactersIn: hash)
        #expect(hashCharacters.isSubset(of: hexCharacters))
    }

    // MARK: - API Key Generation Tests

    @Test("APIKey.generateAPIKey produces unique keys in a valid format")
    func testGenerateAPIKeyFormat() {
        let key = APIKey.generateAPIKey()

        #expect(key.hasPrefix("sk_"))
        #expect(key.count > 10)  // Should be reasonably long

        // Should have the format: sk_[prefix]_[key]
        let components = key.components(separatedBy: "_")
        #expect(components.count == 3)
        #expect(components[0] == "sk")

        #expect(APIKey.generateAPIKey() != key)
    }
}
