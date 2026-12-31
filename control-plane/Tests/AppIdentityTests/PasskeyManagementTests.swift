import Fluent
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

func makeIdentityTestSession(for user: User, on db: Database) async throws -> (session: CLISession, token: String) {
    let access = CLISession.generateAccessToken()
    let session = CLISession(
        userID: try user.requireID(), clientName: "cli",
        accessTokenHash: CLISession.hashToken(access), accessTokenPrefix: String(access.prefix(12)),
        accessTokenExpiresAt: Date().addingTimeInterval(3600),
        refreshTokenHash: CLISession.hashToken(CLISession.generateRefreshToken()),
        refreshTokenExpiresAt: Date().addingTimeInterval(86400))
    try await session.save(on: db)
    return (session, access)
}

/// Self-service passkey management (`/api/users/me/passkeys`) and the profile
/// fields it sits next to.
@Suite("Passkey Management Tests", .serialized, .postgresFixture)
final class PasskeyManagementTests: BaseTestCase {

    // MARK: - Helpers

    @discardableResult
    private func makeCredential(
        for user: User,
        name: String? = nil,
        on db: Database
    ) async throws -> UserCredential {
        let credential = UserCredential(
            userID: try user.requireID(),
            credentialID: Data(UUID().uuidString.utf8),
            publicKey: Data("public-key".utf8),
            name: name
        )
        try await credential.save(on: db)
        return credential
    }

    private func makeUser(
        username: String,
        on db: Database
    ) async throws -> User {
        let user = User(
            username: username,
            email: "\(username)@example.com",
            displayName: username
        )
        try await user.save(on: db)
        return user
    }

    // MARK: - List

    @Test("list needs a login and returns only the caller's passkeys")
    func testListScopedToCaller() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            let other = try await makeUser(username: "other", on: app.db)
            try await makeCredential(for: testUser, name: "Mine", on: app.db)
            try await makeCredential(for: other, name: "Theirs", on: app.db)

            let cookies = try await testUser.browserCookies(on: app)
            try await app.test(.GET, "/api/users/me/passkeys") { req in
                req.headers.cookie = cookies
            } afterResponse: { res in
                #expect(res.status == .ok)
                let passkeys = try res.content.decode([PasskeyResponse].self)
                #expect(passkeys.count == 1)
                #expect(passkeys.first?.name == "Mine")
            }

            try await app.test(.GET, "/api/users/me/passkeys") { res in
                #expect(res.status == .unauthorized)
            }
        }
    }

    // MARK: - Rename

    @Test("rename updates the label, but not to an over-long one or on another user's passkey")
    func testRename() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            let other = try await makeUser(username: "other", on: app.db)
            let mine = try await makeCredential(for: testUser, on: app.db)
            let theirs = try await makeCredential(for: other, name: "Theirs", on: app.db)
            let cookies = try await testUser.browserCookies(on: app)
            func rename(_ credential: UserCredential, to name: String) async throws -> TestingHTTPResponse {
                try await app.sendRequest(
                    .PATCH, "/api/users/me/passkeys/\(credential.requireID())",
                    beforeRequest: { req in
                        req.headers.cookie = cookies
                        try req.content.encode(RenamePasskeyRequest(name: name))
                    })
            }

            let renamed = try await rename(mine, to: "  Work laptop  ")
            #expect(renamed.status == .ok)
            #expect(try renamed.content.decode(PasskeyResponse.self).name == "Work laptop")

            #expect(try await rename(mine, to: String(repeating: "a", count: 65)).status == .badRequest)
            #expect(try await rename(theirs, to: "Stolen").status == .notFound)
            let names = try await UserCredential.query(on: app.db).all().compactMap(\.name)
            #expect(Set(names) == ["Work laptop", "Theirs"])
        }
    }

    // MARK: - Delete

    @Test("deleting the only passkey is refused")
    func testDeleteLastPasskeyRefused() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            let credential = try await makeCredential(for: testUser, on: app.db)
            let cookies = try await testUser.browserCookies(on: app)

            try await app.test(.DELETE, "/api/users/me/passkeys/\(credential.id!)") { req in
                req.headers.cookie = cookies
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            let remaining = try await UserCredential.query(on: app.db).count()
            #expect(remaining == 1)
        }
    }

    @Test("deleting a passkey succeeds while another remains")
    func testDeleteWithSpare() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            let first = try await makeCredential(for: testUser, name: "First", on: app.db)
            try await makeCredential(for: testUser, name: "Second", on: app.db)
            let cookies = try await testUser.browserCookies(on: app)

            try await app.test(.DELETE, "/api/users/me/passkeys/\(first.id!)") { req in
                req.headers.cookie = cookies
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            let remaining = try await UserCredential.query(on: app.db).all()
            #expect(remaining.count == 1)
            #expect(remaining.first?.name == "Second")
        }
    }

    @Test("an OIDC-linked account may remove its last passkey")
    func testDeleteLastPasskeyAllowedForOIDCUser() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            let provider = OIDCProvider(
                organizationID: try testOrganization.requireID(),
                name: "idp",
                clientID: "client",
                clientSecret: "secret",
                issuer: "https://idp.example.com"
            )
            try await provider.save(on: app.db)
            testUser.linkToOIDCProvider(try provider.requireID(), subject: "sub-1")
            try await testUser.save(on: app.db)

            let credential = try await makeCredential(for: testUser, on: app.db)
            let cookies = try await testUser.browserCookies(on: app)

            try await app.test(.DELETE, "/api/users/me/passkeys/\(credential.id!)") { req in
                req.headers.cookie = cookies
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
        }
    }

    // MARK: - Credential type

    @Test("Only the browser owner can use registration to enroll another passkey")
    func browserEnrollmentOnly() async throws {
        try await withTestApp { app in
            let user = try await self.makeUser(username: "browser", on: app.db)
            try await self.makeCredential(for: user, on: app.db)
            let cookie = try await user.browserCookies(on: app)
            let key = try await user.generateAPIKey(on: app.db)
            let cli = try await makeIdentityTestSession(for: user, on: app.db)
            try await app.test(.POST, "/auth/register/begin") { req in
                req.headers.cookie = cookie
                try req.content.encode(RegistrationBeginRequest(username: user.username))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            let challenge = try #require(
                try await AuthenticationChallenge.query(on: app.db)
                    .filter(\.$userID == user.requireID()).first())
            for token in [key, cli.token] {
                try await app.test(.POST, "/auth/register/begin") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(RegistrationBeginRequest(username: user.username))
                } afterResponse: { res in
                    #expect(res.status == .forbidden)
                }
                try await app.test(.POST, "/auth/register/finish") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    req.headers.contentType = .json
                    req.body = ByteBuffer(
                        string: """
                            {"challenge":"\(challenge.challenge)","response":{"id":"YQ","rawId":"YQ","type":"public-key",
                            "response":{"clientDataJSON":"e30","attestationObject":"YQ"}}}
                            """)
                } afterResponse: { res in
                    #expect(res.status == .forbidden)
                }
            }
            #expect(try await AuthenticationChallenge.query(on: app.db).count() == 1)
        }
    }

    @Test("API keys cannot manage passkeys")
    func testAPIKeyCannotMutatePasskeys() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            let first = try await makeCredential(for: testUser, on: app.db)
            try await makeCredential(for: testUser, on: app.db)

            try await app.test(.DELETE, "/api/users/me/passkeys/\(first.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }

            try await app.test(.POST, "/api/users/me/passkeys/begin") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    // MARK: - Add ceremony

    @Test("begin issues a challenge in the add-passkey namespace")
    func testAddBeginStoresNamespacedChallenge() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            let cookies = try await testUser.browserCookies(on: app)

            try await app.test(.POST, "/api/users/me/passkeys/begin") { req in
                req.headers.cookie = cookies
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            let challenges = try await AuthenticationChallenge.query(on: app.db).all()
            #expect(challenges.count == 1)
            #expect(challenges.first?.operation == PasskeyController.addChallengeOperation)
            #expect(challenges.first?.userID == testUser.id)
        }
    }

    @Test("begin is refused past the per-account passkey limit")
    func testAddBeginLimit() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            for index in 0..<PasskeyController.maxPasskeysPerUser {
                try await makeCredential(for: testUser, name: "key-\(index)", on: app.db)
            }
            let cookies = try await testUser.browserCookies(on: app)

            try await app.test(.POST, "/api/users/me/passkeys/begin") { req in
                req.headers.cookie = cookies
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
            try await app.test(.POST, "/auth/register/begin") { req in
                req.headers.cookie = cookies
                try req.content.encode(RegistrationBeginRequest(username: testUser.username))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    @Test("a disabled account cannot start an add ceremony")
    func testAddBeginRejectsDisabledAccount() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            testUser.disabledAt = Date()
            try await testUser.save(on: app.db)
            let cookies = try await testUser.browserCookies(on: app)

            try await app.test(.POST, "/api/users/me/passkeys/begin") { req in
                req.headers.cookie = cookies
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    // MARK: - Profile fields

    @Test("a user can change their own username")
    func testUsernameUpdate() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)

            try await app.test(.PUT, "/api/users/\(testUser.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(
                    UpdateUserRequest(username: "  new.name  ", displayName: "New Name"))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let user = try res.content.decode(User.Public.self)
                #expect(user.username == "new.name")
                #expect(user.displayName == "New Name")
            }
        }
    }

    @Test("a taken username and an invalid username or email are rejected")
    func testProfileValidation() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            _ = try await makeUser(username: "taken", on: app.db)
            let path = try "/api/users/\(testUser.requireID())"

            for invalid in ["ab", "has space", "with@sign", String(repeating: "x", count: 65)] {
                let response = try await app.send(.PUT, path, json: ["username": invalid], token: authToken)
                #expect(response.status == .badRequest, "expected \(invalid) to be rejected")
            }
            let taken = try await app.send(.PUT, path, json: ["username": "taken"], token: authToken)
            #expect(taken.status == .conflict)
            let email = try await app.send(.PUT, path, json: ["email": "not-an-email"], token: authToken)
            #expect(email.status == .badRequest)
        }
    }

    @Test("SCIM-provisioned accounts cannot be edited here")
    func testSCIMProvisionedUpdateForbidden() async throws {
        try await withTestApp { app in
            try await setupCommonTestData(on: app.db)
            testUser.scimProvisioned = true
            try await testUser.save(on: app.db)

            try await app.test(.PUT, "/api/users/\(testUser.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(UpdateUserRequest(displayName: "Renamed"))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }
}
