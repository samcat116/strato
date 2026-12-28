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
                req.auth.login(user)
                req.stampSessionEpoch(for: user)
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
            let response = try await app.sendRequest(.GET, "/auth/session", headers: headers)
            #expect(response.status == .ok)
            #expect(response.headers.first(name: "Secure-Session-Registration") == nil)
            #expect(response.headers.setCookie?[DeviceSessionMiddleware.cookie] == nil)
            let empty = try await app.sendRequest(.POST, "/auth/dbsc/start", headers: headers)
            #expect(empty.status == .unauthorized)
            #expect(try await app.sendRequest(.GET, "/auth/session", headers: headers).status == .ok)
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
            let sessionID = try #require(headers.cookie?["vapor-session"]?.string)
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
        }
    }

    @Test("Loss of binding state denies both use and renewal", arguments: ["dbsc_key", "dbsc_grant", "dbsc_id"])
    func incompleteBinding(field: String) async throws {
        try await enroll { app, _, headers, id, cookie in
            let sessionID = SessionID(string: try #require(headers.cookie?["vapor-session"]?.string))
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
