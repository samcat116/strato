import Fluent
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Pins the issue #482 pre-cutover audit decision for `/api/api-keys`: API
/// keys are identity-plane, deliberately outside the IAM resource tree (design
/// phase-0 decision: API keys unchanged for now). Authorization is login plus
/// row scoping to the calling user — another user's key is a 404, never
/// visible, and never mutable. The default-deny middleware keeps these routes
/// on login-only at cutover.
@Suite("API Key Ownership Tests", .serialized, .postgresFixture)
final class APIKeyOwnershipTests {

    private func withTwoUsers(
        _ test: (Application, User, String, User, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let alice = try await builder.createUser(
                username: "keyowner", email: "keyowner@example.com", displayName: "Key Owner")
            let aliceToken = try await alice.generateAPIKey(on: app.db)
            let mallory = try await builder.createUser(
                username: "keyother", email: "keyother@example.com", displayName: "Key Other")
            let malloryToken = try await mallory.generateAPIKey(on: app.db)

            try await test(app, alice, aliceToken, mallory, malloryToken)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    @Test("Another user's API key is invisible and immutable — 404, never 403")
    func crossUserKeyAccessIs404() async throws {
        try await withTwoUsers { app, alice, aliceToken, _, malloryToken in
            // Alice's persisted key row (the one backing her bearer token).
            let aliceKey = try #require(
                try await APIKey.query(on: app.db)
                    .filter(\.$user.$id == alice.id!)
                    .first())

            // The owner sees it.
            try await app.test(.GET, "/api/api-keys/\(aliceKey.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: aliceToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            // Another user gets 404 on every verb — existence is not leaked.
            try await app.test(.GET, "/api/api-keys/\(aliceKey.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: malloryToken)
            } afterResponse: { res in
                #expect(res.status == .notFound)
            }
            try await app.test(.PATCH, "/api/api-keys/\(aliceKey.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: malloryToken)
                try req.content.encode(["isActive": false])
            } afterResponse: { res in
                #expect(res.status == .notFound)
            }
            try await app.test(.DELETE, "/api/api-keys/\(aliceKey.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: malloryToken)
            } afterResponse: { res in
                #expect(res.status == .notFound)
            }

            // And the listing shows only the caller's own keys.
            try await app.test(.GET, "/api/api-keys") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: malloryToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let keys = try res.content.decode([APIKeyResponse].self)
                #expect(!keys.contains { $0.id == aliceKey.id })
            }
        }
    }

    @Test("API key requests reject legacy scopes and responses omit them")
    func legacyScopesAreAbsentFromWire() async throws {
        try await withTwoUsers { app, alice, aliceToken, _, _ in
            try await app.test(.POST, "/api/api-keys") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: aliceToken)
                req.headers.contentType = .json
                req.body = ByteBuffer(string: #"{"name":"legacy","scopes":["read"]}"#)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }

            let existing = try #require(
                try await APIKey.query(on: app.db)
                    .filter(\.$user.$id == alice.id!)
                    .first())
            try await app.test(.PATCH, "/api/api-keys/\(existing.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: aliceToken)
                req.headers.contentType = .json
                req.body = ByteBuffer(string: #"{"scopes":["write"]}"#)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }

            try await app.test(.POST, "/api/api-keys") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: aliceToken)
                req.headers.contentType = .json
                req.body = ByteBuffer(
                    string: #"{"name":"canonical","restriction":{"actions":["read"]}}"#)
            } afterResponse: { res in
                #expect(res.status == .ok)
                #expect(!res.body.string.contains("scopes"))
                let created = try res.content.decode(CreateAPIKeyResponse.self)
                #expect(created.restriction.actions == ["read"])
            }
        }
    }

    @Test("API keys take and return a node scope by the documented field names")
    func apiKeyNodeScopeFieldNames() async throws {
        try await withTwoUsers { app, _, token, _, _ in
            let first = UUID()
            let second = UUID()

            var created: CreateAPIKeyResponse?
            try await app.test(.POST, "/api/api-keys") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.contentType = .json
                req.body = ByteBuffer(
                    string: #"""
                        {"name":"scoped","restriction":{"actions":["read"],"nodeType":"project","nodeId":"\#(first)"}}
                        """#)
            } afterResponse: { res async in
                #expect(res.status == .ok, "\(res.body.string)")
                #expect(res.body.string.contains(#""nodeId":"\#(first)""#))
                created = try? res.content.decode(CreateAPIKeyResponse.self)
            }
            let id = try #require(created?.id)

            // The old spelling is refused, not ignored: ignoring it would issue
            // a key without the node scope.
            try await app.test(.POST, "/api/api-keys") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.contentType = .json
                req.body = ByteBuffer(
                    string: #"{"name":"legacy","restriction":{"actions":["read"],"nodeID":"\#(first)"}}"#)
            } afterResponse: { res async in
                #expect(res.status == .badRequest)
            }

            try await app.test(.PATCH, "/api/api-keys/\(id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.contentType = .json
                req.body = ByteBuffer(
                    string: #"{"restriction":{"actions":["read"],"nodeType":"project","nodeId":"\#(second)"}}"#)
            } afterResponse: { res async in
                #expect(res.status == .ok, "\(res.body.string)")
                #expect(res.body.string.contains(#""nodeId":"\#(second)""#))
            }
        }
    }

    @Test("A key made with an expiring key ends no later than that key")
    func successorExpiry() async throws {
        try await withTwoUsers { app, alice, aliceToken, _, _ in
            let issuer = try #require(
                try await APIKey.query(on: app.db).filter(\.$user.$id == alice.requireID()).first())
            struct Creation: Content {
                let name: String
                let expiresInDays: Int?
            }
            func create(expiresInDays: Int?) async throws -> Date? {
                let response = try await app.sendRequest(.POST, "/api/api-keys") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: aliceToken)
                    try req.content.encode(Creation(name: "successor", expiresInDays: expiresInDays))
                }
                #expect(response.status == .ok)
                return try response.content.decode(CreateAPIKeyResponse.self).expiresAt
            }
            // A key without an end sets none.
            #expect(try await create(expiresInDays: nil) == nil)

            let end = Date().addingTimeInterval(3 * 86400)
            issuer.expiresAt = end
            try await issuer.save(on: app.db)
            for days in [nil, 30] {
                let expiresAt = try #require(try await create(expiresInDays: days))
                #expect(abs(expiresAt.timeIntervalSince(end)) < 2)
            }
            #expect(try #require(try await create(expiresInDays: 1)) < end)
        }
    }
}
