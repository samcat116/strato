import Foundation
import HTTPTypes
import StratoAPIClient
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import StratoCLICore

@Suite("Outside OIDC CLI sign-in")
struct OutsideTokenFlowTests {
    private let server = URL(string: "https://strato.example.com")!
    private let accountID = UUID(uuidString: "00000000-0000-0000-0000-000000000123")!

    private static func token(_ value: String) -> MockTransport.ScriptedResponse {
        .init(
            statusCode: 200,
            json: """
                {"access_token":"\(value)","issued_token_type":"urn:ietf:params:oauth:token-type:access_token",
                 "token_type":"DPoP","expires_in":3600}
                """)
    }

    @Test("The default GitHub audience removes standard ports and URL paths")
    func defaultAudience() throws {
        #expect(
            try OutsideTokenSource.defaultAudience(for: URL(string: "https://strato.example.com:443/api")!)
                == "https://strato.example.com")
        #expect(
            try OutsideTokenSource.defaultAudience(for: URL(string: "https://strato.example.com:8443/api")!)
                == "https://strato.example.com:8443")
    }

    @Test("Service account logout requires a revocation capability response")
    func revocationSupport() async throws {
        let oldServer = DeviceFlow(
            serverURL: server, transport: MockTransport(responses: [.empty(statusCode: 200)]))
        await #expect(throws: CLIError.self) {
            try await oldServer.revoke(token: "sat_old", requireServiceAccountSupport: true)
        }
        var headers: HTTPFields = [:]
        headers[HTTPField.Name("X-Strato-Service-Account-Revoke")!] = "supported"
        let currentServer = DeviceFlow(
            serverURL: server,
            transport: MockTransport(responses: [.init(statusCode: 200, json: "", headers: headers)]))
        try await currentServer.revoke(token: "sat_current", requireServiceAccountSupport: true)
    }

    @Test("Sign-out and renewal share a lock so renewal cannot restore deleted credentials")
    func logoutRefreshRace() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let file = directory.appendingPathComponent("outside.jwt")
            try Data("fresh.jwt".utf8).write(to: file)
            let store = CredentialStore(directory: directory)
            try store.store(
                StoredCredentials(
                    accessToken: "sat_expired", expiresAt: Date().addingTimeInterval(-5),
                    deviceKey: .create(),
                    serviceAccount: ServiceAccountLogin(accountID: accountID, source: .file(path: file.path))),
                for: "ci")
            let transport = MockTransport(responses: [Self.token("sat_renewed")])
            let session = StratoClient.authenticatedSession(
                serverURL: server, contextName: "ci", credentialStore: store, transport: transport)
            let renewal = try await store.withRefreshLock {
                let task = Task { try await session.credentials.authorization() }
                try await Task.sleep(for: .milliseconds(100))
                try store.delete(for: "ci")
                return task
            }
            await #expect(throws: CLIError.self) { try await renewal.value }
            #expect(try store.credentials(for: "ci") == nil)
            #expect(transport.recordedRequests.isEmpty)
        }
    }

    @Test("GitHub Actions requests the selected audience and explains missing permission")
    func githubActions() async throws {
        let source = OutsideTokenSource.githubActions(audience: "https://strato.example.com")
        let environment = [
            "ACTIONS_ID_TOKEN_REQUEST_URL": "https://actions.githubusercontent.com/oidc?existing=1",
            "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "runner-secret",
        ]
        let request = try OutsideTokenSource.githubActionsRequest(
            audience: "https://strato.example.com", environment: environment)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer runner-secret")
        let url = try #require(request.url)
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(query.contains(URLQueryItem(name: "existing", value: "1")))
        #expect(query.contains(URLQueryItem(name: "audience", value: "https://strato.example.com")))
        let obtained = try await source.token(
            environment: environment,
            fetch: { _ in
                (Data(#"{"value":"outside.jwt"}"#.utf8), 200)
            })
        #expect(obtained == "outside.jwt")
        do {
            _ = try await source.token(environment: [:], fetch: { _ in (Data(), 200) })
            Issue.record("GitHub Actions sign-in accepted missing OIDC permission")
        } catch let error as CLIError {
            #expect(error.description.contains("permissions: id-token: write"))
        }
    }

    @Test("A token file is reread for each exchange and only the Strato token is stored")
    func fileRenewal() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let file = directory.appendingPathComponent("outside.jwt")
            try Data("first.jwt\n".utf8).write(to: file)
            let login = ServiceAccountLogin(accountID: accountID, source: .file(path: file.path))
            let transport = MockTransport(responses: [Self.token("sat_first"), Self.token("sat_second")])
            let key = DeviceKey.create()
            let flow = OutsideTokenFlow(
                client: StratoClient.publicEndpoints(
                    serverURL: server, signer: try ProofSigner(key), transport: transport))
            let first = try await flow.exchange(login)
            #expect(first.accessToken == "sat_first")
            try Data("second.jwt\n".utf8).write(to: file)
            let second = try await flow.exchange(login)
            #expect(second.accessToken == "sat_second")
            let requests = transport.recordedRequests
            #expect(requests.count == 2)
            #expect(requests.allSatisfy { $0.path == "/oauth/token" })
            #expect(requests[0].bodyText.contains("first.jwt"))
            #expect(requests[1].bodyText.contains("second.jwt"))
            #expect(requests.allSatisfy { $0.request.headerFields[.dpop] != nil })

            let store = CredentialStore(directory: directory)
            try store.store(
                StoredCredentials(
                    accessToken: second.accessToken, expiresAt: Date().addingTimeInterval(3600),
                    deviceKey: key, serviceAccount: login), for: "ci")
            let stored = try String(contentsOf: store.credentialsFile, encoding: .utf8)
            #expect(!stored.contains("first.jwt"))
            #expect(!stored.contains("second.jwt"))
            #expect(!stored.contains("runner-secret"))
            #expect(try store.credentials(for: "ci")?.serviceAccount == login)
        }
    }

    @Test("An expired service account credential exchanges again before authorizing")
    func renewExpired() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let file = directory.appendingPathComponent("outside.jwt")
            try Data("fresh.jwt".utf8).write(to: file)
            let login = ServiceAccountLogin(accountID: accountID, source: .file(path: file.path))
            let store = CredentialStore(directory: directory)
            try store.store(
                StoredCredentials(
                    accessToken: "sat_expired", expiresAt: Date().addingTimeInterval(-5),
                    deviceKey: .create(), serviceAccount: login), for: "ci")
            let transport = MockTransport(responses: [
                Self.token("sat_renewed"),
                .init(statusCode: 200, json: #"{"items":[],"total":0,"limit":1,"offset":0}"#),
            ])
            let session = StratoClient.authenticatedSession(
                serverURL: server, contextName: "ci", credentialStore: store, transport: transport)
            let authorization = try await session.credentials.authorization()
            #expect(authorization.accessToken == "sat_renewed")
            _ = try await session.client.listVMs(query: .init(limit: 1)).ok
            #expect(transport.recordedRequests.map(\.path) == ["/oauth/token", "/api/vms"])
            #expect(transport.recordedRequests.last?.authorization == "DPoP sat_renewed")
            #expect(try store.credentials(for: "ci")?.accessToken == "sat_renewed")
            #expect(try store.credentials(for: "ci")?.refreshToken == nil)
        }
    }
}
