import AppTestSupport
import Crypto
import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Device-bound browser sessions", .serialized, .postgresFixture)
struct DeviceSessionTests {
    private let key = P256.Signing.PrivateKey()
    /// Its name over HTTPS, without which there is no binding.
    private let sessionCookie = "__Host-vapor-session"

    private func proof(_ challenge: String, registering: Bool, algorithm: String = "ES256") throws -> String {
        var header: [String: Any] = ["alg": algorithm, "typ": "dbsc+jwt"]
        if registering {
            let bytes = key.publicKey.rawRepresentation
            header["jwk"] = [
                "kty": "EC", "crv": "P-256",
                "x": Base64URL.encode(Data(bytes.prefix(32))),
                "y": Base64URL.encode(Data(bytes.suffix(32))),
            ]
        }
        let encoded = Base64URL.encode(try JSONSerialization.data(withJSONObject: header))
        let claims = Base64URL.encode(try JSONEncoder().encode(["jti": challenge]))
        let message = "\(encoded).\(claims)"
        let signature = try key.signature(for: Data(message.utf8))
        return "\(message).\(Base64URL.encode(signature.rawRepresentation))"
    }

    private func login(
        https: Bool = true, _ test: (Application, User, HTTPHeaders, String?) async throws -> Void
    ) async throws {
        try await withTestApp(configureApp: { app in
            try await configure(
                app, environmentVariables: ["HTTP_TLS_ENABLED": https ? "true" : "false", "RATE_LIMIT_ENABLED": "true"])
        }) { app in
            let user = try await TestDataBuilder(db: app.db).createUser()
            app.post("auth", "fixture") { req -> HTTPStatus in
                try await req.beginSession(for: user)
                return .ok
            }
            let response = try await app.sendRequest(.POST, "/auth/fixture")
            #expect(response.status == .ok)
            var headers = HTTPHeaders()
            headers.cookie = response.headers.setCookie
            let offer = response.headers.first(name: "Secure-Session-Registration")
            try await test(app, user, headers, offer)
        }
    }

    @Test(
        "An ignored HTTPS offer leaves ordinary cookie authentication intact. HTTP has no offer",
        arguments: [true, false])
    func fallback(https: Bool) async throws {
        try await login(https: https) { app, _, headers, offer in
            #expect((offer != nil) == https)
            #expect(headers.cookie?[https ? sessionCookie : "vapor-session"] != nil)
            let response = try await app.sendRequest(.GET, "/auth/session", headers: headers)
            #expect(response.status == .ok)
            #expect(response.headers.first(name: "Secure-Session-Registration") == nil)
            #expect(response.headers.setCookie?[DeviceSessionMiddleware.cookie] == nil)
            let empty = try await app.sendRequest(.POST, "/auth/dbsc/start", headers: headers)
            #expect(empty.status == .unauthorized)
            #expect(try await app.sendRequest(.GET, "/auth/session", headers: headers).status == .ok)
        }
    }

    @Test("Ending a session removes its cookie with the attributes that browsers require", arguments: [true, false])
    func removesSessionCookie(byLogout: Bool) async throws {
        try await login { app, user, headers, _ in
            if !byLogout {
                user.sessionEpoch += 1
                try await user.save(on: app.db)
            }
            let response = try await app.sendRequest(
                byLogout ? .POST : .GET, byLogout ? "/auth/logout" : "/auth/session", headers: headers)
            #expect(response.status == (byLogout ? .ok : .unauthorized))
            let removed = try #require(response.headers.setCookie?[sessionCookie])
            #expect(removed.string.isEmpty)
            #expect(try #require(removed.expires) < Date())
            #expect(removed.isSecure && removed.path == "/" && removed.domain == nil)
        }
    }

    private func enroll(
        _ test: (Application, User, HTTPHeaders, String, HTTPCookies.Value) async throws -> Void
    ) async throws {
        try await login { app, user, headers, offer in
            let registration = try #require(offer)
            #expect(registration.hasPrefix("(ES256 RS256);path=\"/auth/dbsc/start\";challenge=\""))
            let nonce = try #require(registration.split(separator: "\"").last.map(String.init))
            var start = headers
            for token in [
                try proof("unrelated", registering: true),
                try proof(nonce, registering: true, algorithm: "HS256"),
                try proof(nonce, registering: false),
            ] {
                start.replaceOrAdd(name: "Secure-Session-Response", value: token)
                #expect(try await app.sendRequest(.POST, "/auth/dbsc/start", headers: start).status == .unauthorized)
            }
            start.replaceOrAdd(name: "Secure-Session-Response", value: try proof(nonce, registering: true))
            let result = try await app.sendRequest(.POST, "/auth/dbsc/start", headers: start)
            #expect(result.status == .ok)
            let cookie = try #require(result.headers.setCookie?[DeviceSessionMiddleware.cookie])
            #expect(cookie.maxAge == 590)
            #expect(cookie.isSecure && cookie.isHTTPOnly)
            let sessionID = try #require(headers.cookie?[sessionCookie]?.string)
            let stored = try await app.peekSession(SessionID(string: sessionID))
            let grantKey = try #require(stored?["dbsc_grant"])
            #expect(DeviceSessionMiddleware.validGrant(cookie.string, key: grantKey))
            #expect(
                !DeviceSessionMiddleware.validGrant(
                    cookie.string, key: grantKey, now: Date().addingTimeInterval(601)))
            #expect(!DeviceSessionMiddleware.validGrant(cookie.string, key: "different"))
            struct Configuration: Decodable {
                let session_identifier: String
                let refresh_url: String
            }
            let config = try result.content.decode(Configuration.self)
            #expect(config.refresh_url == "/auth/dbsc/refresh")
            try await test(app, user, headers, config.session_identifier, cookie)
        }
    }

    @Test("Only the registered key renews the companion and the challenge is single use")
    func renew() async throws {
        try await enroll { app, _, headers, id, cookie in
            var both = headers
            both.cookie?[DeviceSessionMiddleware.cookie] = cookie
            #expect(try await app.sendRequest(.GET, "/auth/session", headers: both).status == .ok)
            var refresh = headers
            let path = "/auth/dbsc/refresh"
            refresh.add(name: "Sec-Secure-Session-Id", value: id)
            let challenge = try await app.sendRequest(.POST, path, headers: refresh)
            #expect(challenge.status == .forbidden)
            #expect(
                challenge.headers.first(name: "X-RateLimit-Limit")
                    == app.controlPlaneConfiguration
                    .int(.rateLimitAPIMax).description)
            let value = try #require(challenge.headers.first(name: "Secure-Session-Challenge"))
            #expect(value.hasSuffix(";id=\"\(id)\""))
            let nonce = try #require(value.split(separator: "\"").first.map(String.init))
            let other = DeviceSessionTests()
            for invalid in [
                try other.proof(nonce, registering: false),
                try proof(nonce, registering: true),
                try proof("unrelated", registering: false),
            ] {
                refresh.replaceOrAdd(name: "Secure-Session-Response", value: invalid)
                #expect(try await app.sendRequest(.POST, path, headers: refresh).status == .unauthorized)
            }
            refresh.replaceOrAdd(name: "Secure-Session-Response", value: try proof(nonce, registering: false))
            let renewed = try await app.sendRequest(.POST, path, headers: refresh)
            #expect(renewed.status == .ok)
            // A proactive renewal must not break in-flight requests.
            let concurrent = try await app.sendRequest(.GET, "/auth/session", headers: both)
            #expect(concurrent.status == .ok)
            let next = try #require(renewed.headers.setCookie?[DeviceSessionMiddleware.cookie])
            #expect(next.string != cookie.string)
            let repeated = try await app.sendRequest(.POST, path, headers: refresh)
            #expect(repeated.status == .forbidden)
            #expect(repeated.headers.setCookie?[DeviceSessionMiddleware.cookie] == nil)
            #expect(repeated.headers.first(name: "Secure-Session-Challenge") != value)
            both.cookie?[DeviceSessionMiddleware.cookie] = next
            #expect(try await app.sendRequest(.GET, "/auth/session", headers: both).status == .ok)
            let logout = try await app.sendRequest(.POST, "/auth/logout", headers: both)
            #expect(logout.status == .ok)
            #expect(logout.headers.setCookie?[DeviceSessionMiddleware.cookie]?.maxAge == 0)
            #expect(try await app.sendRequest(.POST, path, headers: refresh).status == .unauthorized)
        }
    }

    @Test("An enrolled session never falls back to the ordinary cookie")
    func requiresCompanion() async throws {
        try await enroll { app, _, headers, _, _ in
            let response = try await app.sendRequest(.GET, "/auth/session", headers: headers)
            #expect(response.status == .unauthorized)
            let id = SessionID(string: try #require(headers.cookie?[sessionCookie]?.string))
            #expect(try await app.peekSession(id) == nil)
        }
    }

    @Test("An enrolled browser and an API client must authenticate separately")
    func separateCredentials() async throws {
        try await enroll { app, browserUser, headers, _, cookie in
            let client = try await TestDataBuilder(db: app.db).createUser(
                username: "api-client", email: "api-client@example.com")
            var bearer = HTTPHeaders()
            bearer.bearerAuthorization = .init(token: try await client.generateAPIKey(on: app.db))
            let api = try await app.sendRequest(.GET, "/auth/session", headers: bearer)
            #expect(try api.content.decode(SessionResponse.self).user.id == client.id)

            var browser = headers
            browser.cookie?[DeviceSessionMiddleware.cookie] = cookie
            for cookies in [headers.cookie, browser.cookie] {
                var mixed = bearer
                mixed.cookie = cookies
                let result = try await app.sendRequest(.GET, "/auth/session", headers: mixed)
                #expect(result.status == .unauthorized)
            }
            let probe = try await app.sendRequest(.GET, "/auth/session", headers: browser)
            #expect(try probe.content.decode(SessionResponse.self).user.id == browserUser.id)
        }
    }

    @Test(
        "Logout always ends the local session and only a verified browser receives the OIDC logout URL",
        arguments: ["missing", "invalid", "valid"])
    func logout(companion: String) async throws {
        try await enroll { app, _, headers, _, cookie in
            let org = try await TestDataBuilder(db: app.db).createOrganization()
            let provider = OIDCProvider(
                organizationID: try org.requireID(), name: "Test", clientID: "test", clientSecret: "test",
                endSessionEndpoint: "https://idp.example.com/logout")
            try await provider.save(on: app.db)
            let id = SessionID(string: try #require(headers.cookie?[sessionCookie]?.string))
            var data = try #require(try await app.peekSession(id))
            data["oidc_login_provider_id"] = try provider.requireID().uuidString
            data["oidc_login_id_token"] = "fixture"
            let request = Request(application: app, on: app.eventLoopGroup.any())
            _ = try await app.sessions.driver.updateSession(id, to: data, for: request).get()

            var logout = headers
            if companion != "missing" {
                logout.cookie?[DeviceSessionMiddleware.cookie] = companion == "valid" ? cookie : "invalid"
            }
            let response = try await app.sendRequest(.POST, "/auth/logout", headers: logout)
            #expect(response.status == .ok)
            #expect(try await app.peekSession(id) == nil)
            #expect(response.headers.setCookie?[sessionCookie]?.string == "")
            #expect(response.headers.setCookie?[DeviceSessionMiddleware.cookie]?.maxAge == 0)
            let body = try response.content.decode(LogoutResponse.self)
            if companion == "valid" {
                #expect(body.sloUrl?.hasPrefix("https://idp.example.com/logout?") == true)
            } else {
                #expect(body.sloUrl == nil)
            }
        }
    }

    @Test("Loss of binding state denies both use and renewal", arguments: ["dbsc_key", "dbsc_grant", "dbsc_id"])
    func incompleteBinding(field: String) async throws {
        try await enroll { app, _, headers, id, cookie in
            let sessionID = SessionID(string: try #require(headers.cookie?[sessionCookie]?.string))
            var data = try #require(try await app.peekSession(sessionID))
            data[field] = nil
            let request = Request(application: app, on: app.eventLoopGroup.any())
            _ = try await app.sessions.driver.updateSession(sessionID, to: data, for: request).get()
            var refresh = headers
            refresh.add(name: "Sec-Secure-Session-Id", value: id)
            let result = try await app.sendRequest(.POST, "/auth/dbsc/refresh", headers: refresh)
            #expect(result.status == .unauthorized)
            #expect(result.headers.first(name: "Secure-Session-Challenge") == nil)
            var both = headers
            both.cookie?[DeviceSessionMiddleware.cookie] = cookie
            let response = try await app.sendRequest(.GET, "/auth/session", headers: both)
            #expect(response.status == .unauthorized)
        }
    }

    @Test("User revocation applies before a refresh challenge is issued", arguments: [true, false])
    func revoked(disable: Bool) async throws {
        try await enroll { app, user, headers, id, _ in
            if disable { user.disabledAt = Date() } else { user.sessionEpoch += 1 }
            try await user.save(on: app.db)
            var refresh = headers
            refresh.add(name: "Sec-Secure-Session-Id", value: id)
            let result = try await app.sendRequest(.POST, "/auth/dbsc/refresh", headers: refresh)
            #expect(result.status == (disable ? .forbidden : .unauthorized))
            #expect(result.headers.first(name: "Secure-Session-Challenge") == nil)
        }
    }
}
