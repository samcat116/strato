import AppTestSupport
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import Vapor
import VaporTesting

@testable import App

/// Opt-in: run inside a GitHub Actions job with `id-token: write` and a disposable database.
@Suite(
    "Real GitHub Actions OIDC", .postgresFixture,
    .enabled(if: Environment.get("STRATO_RUN_REAL_GITHUB_OIDC_TEST") == "1"))
struct RealGitHubOIDCTests {
    private struct GitHubToken: Decodable {
        let value: String
    }

    private struct Claims: Decodable {
        let iss: String
        let sub: String
        let repository: String
        let ref: String
        let repository_id: String
        let repository_owner_id: String
    }

    private struct Account: Decodable { let id: UUID }
    private struct Trust: Decodable { let id: UUID }

    private func requestToken(audience: String) async throws -> String {
        let requestURL = try #require(Environment.get("ACTIONS_ID_TOKEN_REQUEST_URL"))
        let requestToken = try #require(Environment.get("ACTIONS_ID_TOKEN_REQUEST_TOKEN"))
        var components = try #require(URLComponents(string: requestURL))
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "audience", value: audience)]
        var request = URLRequest(url: try #require(components.url))
        request.setValue("Bearer \(requestToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        return try JSONDecoder().decode(GitHubToken.self, from: data).value
    }

    @Test("GitHub signs in to disposable Strato and removal cuts off access")
    func githubActionsExchange() async throws {
        let audience = "https://strato-ci.example.test"
        let outsideToken = try await requestToken(audience: audience)
        let segments = outsideToken.split(separator: ".")
        try #require(segments.count == 3)
        let payload = try OIDCValidation.decodeBase64URLSafe(String(segments[1]))
        let claims = try JSONDecoder().decode(Claims.self, from: payload)
        let repository = try #require(Environment.get("GITHUB_REPOSITORY"))
        let ref = try #require(Environment.get("GITHUB_REF"))
        let path = repository.split(separator: "/")
        try #require(path.count == 2)
        let immutable = "repo:\(path[0])@\(claims.repository_owner_id)/\(path[1])@\(claims.repository_id):ref:\(ref)"
        let legacy = "repo:\(repository):ref:\(ref)"
        #expect(claims.iss == "https://token.actions.githubusercontent.com")
        #expect(claims.repository == repository)
        #expect(claims.ref == ref)
        #expect(claims.sub == immutable || claims.sub == legacy)
        #expect(!claims.repository_id.isEmpty && !claims.repository_owner_id.isEmpty)

        try await withProjectApp(prefix: "real-github-oidc") { app, _, fixture in
            app.logger.logLevel = .error
            let admin = fixture.token
            let project = try fixture.project.requireID()
            var accountID: UUID?
            try await app.test(.POST, "/api/projects/\(project)/service-accounts") { req in
                req.headers.bearerAuthorization = .init(token: admin)
                try req.content.encode(["name": "github-job"])
            } afterResponse: { response in
                #expect(response.status == .created)
                accountID = try response.content.decode(Account.self).id
            }
            let account = try #require(accountID)
            try await app.test(.PUT, "/api/service-accounts/\(account)/project-role") { req in
                req.headers.bearerAuthorization = .init(token: admin)
                try req.content.encode(["role": "viewer"])
            } afterResponse: { response in
                #expect(response.status == .ok)
            }
            let path = "/api/service-accounts/\(account)/oidc-trusts"
            var trustID: UUID?
            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = .init(token: admin)
                try req.content.encode(
                    ServiceAccountController.CreateOIDCTrustRequest(
                        name: "github-branch", issuer: claims.iss, subject: claims.sub, audience: audience,
                        claims: [
                            "repository_id": claims.repository_id,
                            "repository_owner_id": claims.repository_owner_id,
                        ]))
            } afterResponse: { response in
                #expect(response.status == .created)
                trustID = try response.content.decode(Trust.self).id
            }

            func exchange() async throws -> (HTTPStatus, ByteBuffer) {
                var answer: (HTTPStatus, ByteBuffer)?
                try await app.test(.POST, "/oauth/token") { req in
                    try req.content.encode(
                        [
                            "grant_type": OAuthController.tokenExchangeGrantType,
                            "service_account_id": account.uuidString,
                            "subject_token": outsideToken,
                            "subject_token_type": OAuthController.jwtTokenType,
                        ], as: .urlEncodedForm)
                } afterResponse: { response in
                    answer = (response.status, response.body)
                }
                return try #require(answer)
            }

            let first = try await exchange()
            #expect(first.0 == .ok)
            let issued = try JSONDecoder().decode(OutsideTokenExchangeResponse.self, from: first.1)
            try await app.test(.GET, "/api/projects") { req in
                req.headers.bearerAuthorization = .init(token: issued.accessToken)
            } afterResponse: { response in
                #expect(response.status == .ok)
            }
            try await app.test(.DELETE, "\(path)/\(try #require(trustID))") { req in
                req.headers.bearerAuthorization = .init(token: admin)
            } afterResponse: { response in
                #expect(response.status == .noContent)
            }
            try await app.test(.GET, "/api/projects") { req in
                req.headers.bearerAuthorization = .init(token: issued.accessToken)
            } afterResponse: { response in
                #expect(response.status == .unauthorized)
            }
            let refused = try await exchange()
            #expect(refused.0 == .badRequest)
            #expect(try JSONDecoder().decode(OAuthErrorResponse.self, from: refused.1).error == "invalid_grant")
        }
    }
}
