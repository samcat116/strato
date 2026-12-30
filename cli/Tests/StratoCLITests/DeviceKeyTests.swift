import Crypto
import Foundation
import HTTPTypes
import OpenAPIRuntime
import StratoAPIClient
import StratoShared
import Synchronization
import Testing

@testable import StratoCLICore

@Suite("Logins bound to a key")
struct DeviceKeyTests {
    private static let server = URL(string: "https://strato.example.com/base/")!
    private static let operationID = "01948fd6-3f4e-7a51-9a11-94f4cc4d4b1a"
    private static let operation = #"{"items": [], "total": 0, "limit": 1, "offset": 0}"#
    private static let tokens = """
        {"access_token": "st_new", "token_type": "DPoP", "expires_in": 3600, "refresh_token": "rt_new"}
        """

    /// What the control plane reads from a proof, after it checked the
    /// signature with the key in it.
    private struct Proof: Decodable {
        let jti: String
        let htm: String
        let htu: String
        let iat: Double
        let ath: String?

        init(_ value: String?) throws {
            struct Header: Decodable {
                let typ: String
                let alg: String
                let jwk: [String: String]
            }
            let parts = try #require(value).split(separator: ".").map(String.init)
            try #require(parts.count == 3)
            let header = try JSONDecoder().decode(Header.self, from: try #require(Base64URL.decode(parts[0])))
            #expect(header.typ == "dpop+jwt")
            #expect(header.alg == "ES256")
            #expect(header.jwk["kty"] == "EC")
            #expect(header.jwk["crv"] == "P-256")
            let x = try #require(header.jwk["x"].flatMap(Base64URL.decode))
            let y = try #require(header.jwk["y"].flatMap(Base64URL.decode))
            let key = try P256.Signing.PublicKey(rawRepresentation: x + y)
            let signature = try P256.Signing.ECDSASignature(
                rawRepresentation: try #require(Base64URL.decode(parts[2])))
            #expect(key.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8)))
            self = try JSONDecoder().decode(Self.self, from: try #require(Base64URL.decode(parts[1])))
        }
    }

    /// Answers in order, with headers.
    private final class Server: ClientTransport {
        struct Answer {
            var status = 200
            var json = DeviceKeyTests.operation
            var headers: HTTPFields = [:]

            static func refusal(at date: String) -> Answer {
                Answer(
                    status: 401, json: #"{"error": true, "reason": "The DPoP proof is too old"}"#,
                    headers: [.wwwAuthenticate: #"DPoP algs="ES256", error="invalid_dpop_proof""#, .date: date])
            }
        }

        let answers: Mutex<[Answer]>
        let requests = Mutex<[HTTPRequest]>([])

        init(_ answers: [Answer]) { self.answers = Mutex(answers) }

        func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws
            -> (HTTPResponse, HTTPBody?)
        {
            requests.withLock { $0.append(request) }
            let answer = try #require(answers.withLock { $0.isEmpty ? nil : $0.removeFirst() })
            var headers = answer.headers
            headers[.contentType] = "application/json"
            return (HTTPResponse(status: .init(code: answer.status), headerFields: headers), HTTPBody(answer.json))
        }

        var sent: [HTTPRequest] { requests.withLock { $0 } }
    }

    private func withLogin(
        _ answers: [Server.Answer], expiresAt: Date? = nil,
        _ test: (StratoClient.AuthenticatedSession, Server, CredentialStore) async throws -> Void
    ) async throws {
        try await withTemporaryDirectoryAsync { directory in
            let store = CredentialStore(directory: directory)
            try store.store(
                StoredCredentials(
                    accessToken: "st_old", refreshToken: "rt_old", expiresAt: expiresAt, deviceKey: .create()),
                for: "test")
            let server = Server(answers)
            let session = StratoClient.authenticatedSession(
                serverURL: Self.server, contextName: "test", credentialStore: store, transport: server)
            try await test(session, server, store)
        }
    }

    private func hash(_ token: String) -> String {
        Base64URL.encode(Data(SHA256.hash(data: Data(token.utf8))))
    }

    @Test("Each request carries a proof of its own address and token")
    func signedRequest() async throws {
        try await withLogin([.init(), .init()]) { session, server, _ in
            _ = try await session.client.listVMs(query: .init(limit: 1)).ok
            _ = try await session.client.listVMs(query: .init(limit: 1)).ok
            let requests = server.sent
            #expect(requests.map { $0.headerFields[.authorization] } == ["DPoP st_old", "DPoP st_old"])
            let proofs = try requests.map { try Proof($0.headerFields[.dpop]) }
            #expect(proofs[0].htm == "GET")
            #expect(proofs[0].htu == "https://strato.example.com/base/api/vms")
            #expect(proofs[0].ath == hash("st_old"))
            #expect(abs(proofs[0].iat - Date().timeIntervalSince1970) < 60)
            #expect(proofs[0].jti != proofs[1].jti)
        }
    }

    @Test("A WebSocket is signed as the HTTP request that it starts as")
    func webSocketAddress() async throws {
        try await withLogin([]) { session, _, _ in
            let url = try websocketURL(serverURL: Self.server, path: "/api/exec/1")
            let headers = try await session.credentials.authorization().headers(method: "GET", url: url)
            #expect(headers.map(\.name) == ["Authorization", "DPoP"])
            #expect(try Proof(headers.last?.value).htu == "https://strato.example.com/base/api/exec/1")
        }
    }

    @Test("A refused proof is made again with the server's time, once, and keeps the token")
    func wrongClock() async throws {
        let there = "Mon, 01 Jan 2035 00:00:00 GMT"
        try await withLogin([.refusal(at: there), .init(), .init()]) { session, server, store in
            _ = try await session.client.listVMs(query: .init(limit: 1)).ok
            _ = try await session.client.listVMs(query: .init(limit: 1)).ok
            let requests = server.sent
            #expect(requests.count == 3)
            #expect(requests.allSatisfy { $0.headerFields[.authorization] == "DPoP st_old" })
            let expected = 2_051_222_400.0
            #expect(abs(try Proof(requests[1].headerFields[.dpop]).iat - expected) < 60)
            #expect(abs(try Proof(requests[2].headerFields[.dpop]).iat - expected) < 60)
        }
        try await withLogin([.refusal(at: there), .refusal(at: there)]) { session, server, store in
            await #expect(throws: (any Error).self) { try await session.client.listVMs(query: .init(limit: 1)) }
            #expect(server.sent.count == 2)
            let stored = try store.credentials(for: "test")
            #expect(stored?.accessToken == "st_old")
        }
    }

    @Test("A refresh is signed with the same key, which stays with the new tokens")
    func refresh() async throws {
        let expired = Server.Answer(status: 401, json: #"{"error": true, "reason": "Unauthorized"}"#)
        try await withLogin([expired, .init(json: Self.tokens), .init()]) { session, server, store in
            let key = try #require(try store.credentials(for: "test")?.deviceKey)
            _ = try await session.client.listVMs(query: .init(limit: 1)).ok

            let requests = server.sent
            #expect(requests.count == 3)
            #expect(requests[1].headerFields[.authorization] == nil)
            let proof = try Proof(requests[1].headerFields[.dpop])
            #expect(proof.htm == "POST")
            #expect(proof.htu == "https://strato.example.com/base/oauth/token")
            #expect(proof.ath == nil)
            #expect(requests[2].headerFields[.authorization] == "DPoP st_new")
            #expect(try Proof(requests[2].headerFields[.dpop]).ath == hash("st_new"))

            let stored = try #require(try store.credentials(for: "test"))
            #expect(stored.refreshToken == "rt_new")
            #expect(stored.deviceKey == key)
        }
    }

    @Test("A refresh whose proof is refused doesn't throw the login away")
    func refusedRefresh() async throws {
        let refusal = Server.Answer(
            status: 400, json: #"{"error": "invalid_dpop_proof", "error_description": "Too old"}"#)
        try await withLogin([refusal, refusal], expiresAt: .distantPast) { session, server, store in
            await #expect(throws: (any Error).self) { try await session.credentials.authorization() }
            #expect(server.sent.count == 2)
            let stored = try store.credentials(for: "test")
            #expect(stored?.refreshToken == "rt_old")
        }
        try await withLogin([refusal, .init(json: Self.tokens)], expiresAt: .distantPast) { session, _, _ in
            let renewed = try await session.credentials.authorization()
            #expect(renewed.accessToken == "st_new")
        }
    }

    @Test("Signing in and out shows the key with every request, and other errors still arrive")
    func login() async throws {
        let codes = """
            {"device_code": "dc_1", "user_code": "BCDF-GHJK", "verification_uri": "https://strato.example.com",
             "verification_uri_complete": "https://strato.example.com", "expires_in": 900, "interval": 5}
            """
        let server = Server([
            .init(json: codes), .init(status: 400, json: #"{"error": "authorization_pending"}"#),
            .init(json: Self.tokens), .init(json: ""),
        ])
        let flow = DeviceFlow(
            serverURL: Self.server, signer: try ProofSigner(.create()), transport: server, sleeper: { _ in })
        let token = try await flow.pollForToken(flow.start(clientName: "test"))
        #expect(token.tokenType == "DPoP")
        try await flow.revoke(token: token.refreshToken)
        let proofs = try server.sent.map { try Proof($0.headerFields[.dpop]) }
        #expect(
            proofs.map(\.htu) == [
                "https://strato.example.com/base/oauth/device_authorization",
                "https://strato.example.com/base/oauth/token", "https://strato.example.com/base/oauth/token",
                "https://strato.example.com/base/oauth/revoke",
            ])
        #expect(Set(proofs.map(\.jti)).count == 4)
    }

    @Test("Logins from before there were keys are read as they are")
    func olderCredentials() throws {
        try withTemporaryDirectory { directory in
            let store = CredentialStore(directory: directory)
            try Data(#"{"old": {"accessToken": "st_1", "refreshToken": "rt_1"}}"#.utf8)
                .write(to: store.credentialsFile)
            #expect(try store.credentials(for: "old") == StoredCredentials(accessToken: "st_1", refreshToken: "rt_1"))
        }
    }
}
