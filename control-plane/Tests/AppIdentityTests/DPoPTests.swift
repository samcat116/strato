import AppTestSupport
import Crypto
import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// A client that holds a key, as RFC 9449 describes it.
private struct KeyHolder {
    let key = P256.Signing.PrivateKey()
    var origin = "https://strato.example"

    func proof(
        _ method: HTTPMethod, _ path: String, token: String? = nil, id: String = UUID().uuidString,
        at date: Date = Date(), header changes: [String: String] = [:]
    ) throws -> String {
        let publicKey = key.publicKey.rawRepresentation
        var header: [String: Any] = [
            "typ": "dpop+jwt", "alg": "ES256",
            "jwk": [
                "kty": "EC", "crv": "P-256", "x": Base64URL.encode(publicKey.prefix(32)),
                "y": Base64URL.encode(publicKey.suffix(32)),
            ],
        ]
        for (name, value) in changes { header[name] = value }
        var claims: [String: Any] = [
            "jti": id, "htm": method.rawValue, "htu": origin + path, "iat": Int(date.timeIntervalSince1970),
        ]
        if let token { claims["ath"] = Base64URL.encode(Data(SHA256.hash(data: Data(token.utf8)))) }
        let signed = try [header, claims]
            .map { Base64URL.encode(try JSONSerialization.data(withJSONObject: $0)) }.joined(separator: ".")
        let signature = try key.signature(for: Data(signed.utf8)).rawRepresentation
        return "\(signed).\(Base64URL.encode(signature))"
    }
}

@Suite("DPoP Proof Tests")
struct DPoPProofTests {
    /// Figure 2 of RFC 9449, and the thumbprint of its key in §6.1.
    private let example =
        "eyJ0eXAiOiJkcG9wK2p3dCIsImFsZyI6IkVTMjU2IiwiandrIjp7Imt0eSI6Ik"
        + "VDIiwieCI6Imw4dEZyaHgtMzR0VjNoUklDUkRZOXpDa0RscEJoRjQyVVFVZldWQVdCR"
        + "nMiLCJ5IjoiOVZFNGpmX09rX282NHpiVFRsY3VOSmFqSG10NnY5VERWclUwQ2R2R1JE"
        + "QSIsImNydiI6IlAtMjU2In19.eyJqdGkiOiItQndDM0VTYzZhY2MybFRjIiwiaHRtIj"
        + "oiUE9TVCIsImh0dSI6Imh0dHBzOi8vc2VydmVyLmV4YW1wbGUuY29tL3Rva2VuIiwia"
        + "WF0IjoxNTYyMjYyNjE2fQ.2-GxA6T8lP4vfrg8v-FdWP0A0zdrj8igiMLvqRMUvwnQg"
        + "4PtFLbdLXiOSsX0x7NVY-FNyJK70nfbV37xRZT3Lg"

    @Test("The example of the standard is accepted")
    func standardExample() throws {
        let proof = try DPoPProof(
            example, method: "POST", path: "/token", accessToken: nil, now: Date(timeIntervalSince1970: 1_562_262_616))
        #expect(proof.binding.keyThumbprint == "0ZcOCORZNYy-DWpqq30jZyJGHTN0d2HglBV3uiguA4I")
        #expect(proof.binding.server == "https://server.example.com")
        #expect(proof.identifier == "-BwC3ESc6acc2lTc")
    }

    @Test("A proof is only good for its own request, token and time")
    func otherRequests() throws {
        let client = KeyHolder()
        let now = Date()
        func accepts(_ proof: String, method: String = "GET", path: String = "/api/vms", token: String? = "st_a")
            -> Bool
        {
            (try? DPoPProof(proof, method: method, path: path, accessToken: token, now: now)) != nil
        }
        let proof = try client.proof(.GET, "/api/vms", token: "st_a", at: now)
        #expect(accepts(proof))
        #expect(!accepts(proof, method: "DELETE"))
        #expect(!accepts(proof, path: "/api/vms/1"))
        #expect(!accepts(proof, path: "/api"))
        #expect(!accepts(proof, token: "st_b"))
        #expect(!accepts(try client.proof(.GET, "/api/vms", at: now)))
        #expect(!accepts(try client.proof(.GET, "/api/vms", token: "st_a", id: "", at: now)))

        #expect(accepts(try client.proof(.GET, "/api/vms", token: "st_a", at: now.addingTimeInterval(-290))))
        #expect(!accepts(try client.proof(.GET, "/api/vms", token: "st_a", at: now.addingTimeInterval(-310))))
        #expect(accepts(try client.proof(.GET, "/api/vms", token: "st_a", at: now.addingTimeInterval(50))))
        #expect(!accepts(try client.proof(.GET, "/api/vms", token: "st_a", at: now.addingTimeInterval(70))))
    }

    @Test("A proof that isn't signed as the standard asks is refused")
    func malformedProofs() throws {
        let client = KeyHolder()
        func accepts(_ proof: String) -> Bool {
            (try? DPoPProof(proof, method: "GET", path: "/", accessToken: nil)) != nil
        }
        #expect(accepts(try client.proof(.GET, "/")))
        #expect(accepts(try client.proof(.GET, "")))
        #expect(!accepts(try client.proof(.GET, "/", header: ["typ": "JWT"])))
        #expect(!accepts(try client.proof(.GET, "/", header: ["alg": "none"])))
        #expect(!accepts(""))
        #expect(!accepts("a.b.c"))

        // Someone else's signature under this key.
        let own = try client.proof(.GET, "/").split(separator: ".")
        let other = try KeyHolder().proof(.GET, "/").split(separator: ".")
        #expect(!accepts("\(own[0]).\(own[1]).\(other[2])"))
        #expect(!accepts("\(own[0]).\(own[1])."))
    }

    @Test("Default ports and letter case don't make another server")
    func origins() throws {
        func origin(_ origin: String) throws -> String {
            try DPoPProof(
                KeyHolder(origin: origin).proof(.GET, "/"), method: "GET", path: "/", accessToken: nil
            ).binding.server
        }
        #expect(try origin("https://Strato.Example:443") == "https://strato.example")
        #expect(try origin("http://strato.example:80") == "http://strato.example")
        #expect(try origin("http://strato.example:8080") == "http://strato.example:8080")
        #expect(throws: InvalidDPoPProof.self) { try origin("ftp://strato.example") }
        #expect(throws: InvalidDPoPProof.self) { try origin("https://user@strato.example") }
    }
}

@Suite("DPoP Login Tests", .serialized, .postgresFixture)
struct DPoPLoginTests {
    private struct Answer {
        let status: HTTPStatus
        let headers: HTTPHeaders
        let body: ByteBuffer

        var token: TokenResponse? { try? JSONDecoder().decode(TokenResponse.self, from: body) }
        var error: String? { try? JSONDecoder().decode(OAuthErrorResponse.self, from: body).error }
        var refusesProof: Bool {
            status == .unauthorized
                && headers.first(name: "WWW-Authenticate")?.contains(#"error="invalid_dpop_proof""#) == true
        }
    }

    private func send(
        _ app: Application, _ method: HTTPMethod, _ path: String, json: [String: String]? = nil,
        authorization: String? = nil, proof: String? = nil
    ) async throws -> Answer {
        var answer: Answer?
        try await app.test(
            method, path,
            beforeRequest: { req in
                if let json { try req.content.encode(json, as: .json) }
                if let authorization { req.headers.replaceOrAdd(name: .authorization, value: authorization) }
                if let proof { req.headers.replaceOrAdd(name: "DPoP", value: proof) }
            }
        ) { res async in
            answer = Answer(status: res.status, headers: res.headers, body: res.body)
        }
        return try #require(answer)
    }

    private func user(on app: Application) async throws -> (user: User, apiKey: String) {
        let user = User(username: "keyholder", email: "keyholder@example.com", displayName: "Key Holder")
        try await user.save(on: app.db)
        return (user, try await user.generateAPIKey(on: app.db))
    }

    /// Starts a login and approves it, up to where the client asks for tokens.
    private func approvedCode(_ app: Application, apiKey: String, proof: String?) async throws -> String {
        let start = try await send(app, .POST, "/oauth/device_authorization", proof: proof)
        #expect(start.status == .ok)
        let codes = try JSONDecoder().decode(DeviceAuthorizationResponse.self, from: start.body)
        let approval = try await send(
            app, .POST, "/api/oauth/device/\(codes.userCode)/approve", authorization: "Bearer \(apiKey)")
        #expect(approval.status == .ok)
        return codes.deviceCode
    }

    private func redeem(_ app: Application, _ code: String, proof: String?) async throws -> Answer {
        let authorization = try #require(try await DeviceAuthorization.findByDeviceCode(code, on: app.db))
        authorization.lastPolledAt = nil
        try await authorization.save(on: app.db)
        return try await send(
            app, .POST, "/oauth/token",
            json: ["grant_type": OAuthController.deviceCodeGrantType, "device_code": code], proof: proof)
    }

    private func refresh(_ app: Application, _ token: String, proof: String?) async throws -> Answer {
        try await send(
            app, .POST, "/oauth/token", json: ["grant_type": "refresh_token", "refresh_token": token], proof: proof)
    }

    private func logIn(_ app: Application, _ client: KeyHolder, apiKey: String) async throws -> TokenResponse {
        let code = try await approvedCode(
            app, apiKey: apiKey, proof: client.proof(.POST, "/oauth/device_authorization"))
        let answer = try await redeem(app, code, proof: client.proof(.POST, "/oauth/token"))
        return try #require(answer.token)
    }

    private let sessions = "/api/oauth/sessions"

    @Test("A login with a key works with that key and not without it")
    func boundLogin() async throws {
        try await withTestApp { app in
            let client = KeyHolder()
            let login = try await logIn(app, client, apiKey: user(on: app).apiKey)
            #expect(login.tokenType == "DPoP")
            let token = login.accessToken

            func ask(_ scheme: String, _ proof: String?) async throws -> Answer {
                try await send(app, .GET, sessions, authorization: "\(scheme) \(token)", proof: proof)
            }
            let proof = try client.proof(.GET, sessions, token: token)
            #expect(try await ask("DPoP", proof).status == .ok)
            #expect(try await ask("dpop", client.proof(.GET, sessions, token: token)).status == .ok)

            // The same proof again, none, one of another key, and one for
            // another server.
            #expect(try await ask("DPoP", proof).refusesProof)
            #expect(try await ask("DPoP", nil).refusesProof)
            #expect(try await ask("DPoP", KeyHolder().proof(.GET, sessions, token: token)).refusesProof)
            var elsewhere = client
            elsewhere.origin = "https://other.example"
            #expect(try await ask("DPoP", elsewhere.proof(.GET, sessions, token: token)).refusesProof)

            elsewhere.origin = "https://strato.example/other"
            #expect(try await ask("DPoP", elsewhere.proof(.GET, sessions, token: token)).refusesProof)

            // As a bearer token it is worth nothing, with or without a proof.
            #expect(try await ask("Bearer", nil).status == .unauthorized)
            #expect(
                try await ask("Bearer", client.proof(.GET, sessions, token: token)).status == .unauthorized)
        }
    }

    @Test("A login also works at the configured address")
    func configuredAddress() async throws {
        try await withTestApp { app in
            var client = KeyHolder()
            let login = try await logIn(app, client, apiKey: user(on: app).apiKey)
            client.origin = try #require(
                CrossOriginRequestMiddleware.trustedOrigins(app.controlPlaneConfiguration).first)
            let answer = try await send(
                app, .GET, sessions, authorization: "DPoP \(login.accessToken)",
                proof: client.proof(.GET, sessions, token: login.accessToken))
            #expect(answer.status == .ok)
        }
    }

    @Test("A login works where a proxy serves Strato under a path of its own")
    func underAPath() async throws {
        try await withTestApp { app in
            let client = KeyHolder(origin: "https://example.com/strato")
            let login = try await logIn(app, client, apiKey: user(on: app).apiKey)
            let answer = try await send(
                app, .GET, sessions, authorization: "DPoP \(login.accessToken)",
                proof: client.proof(.GET, sessions, token: login.accessToken))
            #expect(answer.status == .ok)
        }
    }

    @Test("Only the client that asked can redeem its code")
    func boundCode() async throws {
        try await withTestApp { app in
            let client = KeyHolder()
            let code = try await approvedCode(
                app, apiKey: user(on: app).apiKey, proof: client.proof(.POST, "/oauth/device_authorization"))
            #expect(try await redeem(app, code, proof: nil).error == "invalid_dpop_proof")
            #expect(
                try await redeem(app, code, proof: KeyHolder().proof(.POST, "/oauth/token")).error
                    == "invalid_dpop_proof")
            #expect(
                try await redeem(app, code, proof: client.proof(.POST, "/oauth/token")).token?.tokenType == "DPoP")
        }
    }

    @Test("Refreshing takes the key, and those without it can't end the login")
    func boundRefresh() async throws {
        try await withTestApp { app in
            let client = KeyHolder()
            let first = try await logIn(app, client, apiKey: user(on: app).apiKey)

            #expect(try await refresh(app, first.refreshToken, proof: nil).error == "invalid_dpop_proof")
            #expect(
                try await refresh(app, first.refreshToken, proof: KeyHolder().proof(.POST, "/oauth/token")).error
                    == "invalid_dpop_proof")

            let answer = try await refresh(app, first.refreshToken, proof: client.proof(.POST, "/oauth/token"))
            let second = try #require(answer.token)
            #expect(second.tokenType == "DPoP")

            // The old token again, by a thief and then by the owner.
            #expect(try await refresh(app, first.refreshToken, proof: nil).error == "invalid_dpop_proof")
            #expect(try await CLISession.query(on: app.db).filter(\.$revokedAt == nil).count() == 1)
            #expect(
                try await refresh(app, first.refreshToken, proof: client.proof(.POST, "/oauth/token")).error
                    == "invalid_grant")
            #expect(try await CLISession.query(on: app.db).filter(\.$revokedAt == nil).count() == 0)
        }
    }

    @Test("Signing out takes the key too, whichever token is used", arguments: [true, false])
    func boundRevocation(byAccessToken: Bool) async throws {
        try await withTestApp { app in
            let client = KeyHolder()
            let login = try await logIn(app, client, apiKey: user(on: app).apiKey)
            func revoke(_ proof: String?) async throws -> Answer {
                try await send(
                    app, .POST, "/oauth/revoke",
                    json: ["token": byAccessToken ? login.accessToken : login.refreshToken], proof: proof)
            }
            #expect(try await revoke(nil).error == "invalid_dpop_proof")
            #expect(try await revoke(KeyHolder().proof(.POST, "/oauth/revoke")).error == "invalid_dpop_proof")
            #expect(try await CLISession.query(on: app.db).filter(\.$revokedAt == nil).count() == 1)

            #expect(try await revoke(client.proof(.POST, "/oauth/revoke")).status == .ok)
            #expect(try await CLISession.query(on: app.db).filter(\.$revokedAt == nil).count() == 0)
        }
    }

    @Test("Clients without a key keep getting bearer tokens, and may show one with the code")
    func otherClients() async throws {
        try await withTestApp { app in
            let apiKey = try await user(on: app).apiKey
            let plainCode = try await approvedCode(app, apiKey: apiKey, proof: nil)
            let plain = try #require(try await redeem(app, plainCode, proof: nil).token)
            #expect(plain.tokenType == "Bearer")
            #expect(
                try await send(app, .GET, sessions, authorization: "Bearer \(plain.accessToken)").status == .ok)
            // A proof doesn't turn a bearer token into something else.
            let client = KeyHolder()
            #expect(
                try await send(
                    app, .GET, sessions, authorization: "DPoP \(plain.accessToken)",
                    proof: client.proof(.GET, sessions, token: plain.accessToken)
                ).status == .unauthorized)

            let lateCode = try await approvedCode(app, apiKey: apiKey, proof: nil)
            let late = try await redeem(app, lateCode, proof: client.proof(.POST, "/oauth/token"))
            #expect(late.token?.tokenType == "DPoP")
        }
    }

    @Test("An API key made with a CLI login ends when the login would", arguments: [nil, 365, 1])
    func apiKeyOfLogin(days: Int?) async throws {
        try await withTestApp { app in
            let client = KeyHolder()
            let login = try await logIn(app, client, apiKey: user(on: app).apiKey)
            try await app.test(
                .POST, "/api/api-keys",
                beforeRequest: { req in
                    let lifetime = days.map { ", \"expiresInDays\": \($0)" } ?? ""
                    req.body = ByteBuffer(string: "{\"name\": \"from the CLI\"\(lifetime)}")
                    req.headers.contentType = .json
                    req.headers.replaceOrAdd(name: .authorization, value: "DPoP \(login.accessToken)")
                    req.headers.replaceOrAdd(
                        name: "DPoP", value: try client.proof(.POST, "/api/api-keys", token: login.accessToken))
                }
            ) { res async in
                #expect(res.status == .ok)
            }
            let key = try #require(try await APIKey.query(on: app.db).filter(\.$name == "from the CLI").first())
            let end = try #require(key.expiresAt)
            let expected = min(days.map { Double($0) * 86400 } ?? .infinity, CLISession.refreshTokenLifetime)
            // A day of the calendar may be an hour shorter or longer.
            #expect(abs(end.timeIntervalSinceNow - expected) < 3700)
        }
    }
}
