import Foundation
import HTTPTypes
import Testing

@testable import StratoCLICore

@Suite("Requests to any API path")
struct RawAPIRequestTests {
    @Test("The method follows the body unless the caller names one")
    func defaultMethod() throws {
        let body = RawAPIRequest.Body.data(Data("{}".utf8))
        #expect(try RawAPIRequest(path: "/api/vms").method == .get)
        #expect(try RawAPIRequest(path: "/api/vms", body: body).method == .post)
        #expect(try RawAPIRequest(method: "put", path: "/api/vms", body: body).method == .put)
    }

    @Test("A body is JSON unless the caller says otherwise")
    func contentType() throws {
        let body = RawAPIRequest.Body.data(Data("x".utf8))
        #expect(try RawAPIRequest(path: "/x", body: body).headers[.contentType] == "application/json")
        let text = try RawAPIRequest(path: "/x", headers: ["content-type: text/plain"], body: body)
        #expect(text.headers[.contentType] == "text/plain")
    }

    @Test(
        "The login can't be sent to another server",
        arguments: ["https://example.com/api/projects", "//example.com/api/projects", "api/projects", ""])
    func refusesOtherServers(path: String) {
        #expect(throws: CLIError.self) { try RawAPIRequest(path: path) }
    }

    @Test(
        "Malformed headers and a caller's own login are refused",
        arguments: [
            "Authorization: Bearer x", "authorization:x", "DPoP: x", "Range", "Bad Name: x", "X-A: a\r\nX-B: b",
        ])
    func refusesHeaders(line: String) {
        #expect(throws: CLIError.self) { try RawAPIRequest(path: "/x", headers: [line]) }
    }

    @Test("Form fields hold text or a file")
    func formFields() throws {
        let text = try RawAPIRequest.FormField("note=a=b")
        #expect(text.name == "note")
        #expect(text.value == .text("a=b"))
        let file = try RawAPIRequest.FormField("file=@/tmp/disk.raw")
        #expect(file.value == .file(URL(fileURLWithPath: "/tmp/disk.raw")))
        #expect(throws: CLIError.self) { try RawAPIRequest.FormField("file") }
        #expect(throws: CLIError.self) { try RawAPIRequest.FormField("a\"b=c") }
    }
}

/// Two `CredentialSession`s on one directory stand in for two processes: they
/// share the files and nothing else.
@Suite("Refreshing one login from several processes")
struct SharedLoginTests {
    private func expiredLogin(in directory: URL) throws -> CredentialStore {
        let store = CredentialStore(directory: directory)
        try store.store(
            StoredCredentials(
                accessToken: "st_old", refreshToken: "rt_old", expiresAt: Date(timeIntervalSinceNow: -60)),
            for: "test")
        return store
    }

    private func session(_ store: CredentialStore, _ transport: MockTransport) throws -> CredentialSession {
        let server = try #require(URL(string: "https://strato.example.com"))
        return CredentialSession(
            contextName: "test", store: store,
            tokenEndpoint: { StratoClient.publicEndpoints(serverURL: server, signer: $0, transport: transport) })
    }

    private static let rotated = MockTransport.ScriptedResponse(
        statusCode: 200,
        json: #"{"access_token":"st_new","refresh_token":"rt_new","token_type":"Bearer","expires_in":3600}"#)

    @Test("Only one of them sends the refresh token")
    func refreshesOnce() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let store = try expiredLogin(in: directory)
            // A second refresh would find the script empty and fail.
            let transport = MockTransport(responses: [Self.rotated])
            let sessions = try (0..<8).map { _ in try session(store, transport) }
            let tokens = try await withThrowingTaskGroup(of: String.self) { group in
                for session in sessions { group.addTask { try await session.authorization().accessToken } }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(tokens == Array(repeating: "st_new", count: 8))
            #expect(transport.recordedRequests.count == 1)
        }
    }

    @Test("A refused token is replaced by the one another process stored")
    func adoptsStoredLogin() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let store = CredentialStore(directory: directory)
            let first = StoredCredentials(accessToken: "st_1", refreshToken: "rt_1", expiresAt: .distantFuture)
            let second = StoredCredentials(accessToken: "st_2", refreshToken: "rt_2", expiresAt: .distantFuture)
            try store.store(first, for: "test")
            let transport = MockTransport(responses: [])
            let session = try session(store, transport)
            let refused = try await session.authorization()
            #expect(refused.accessToken == "st_1")

            try store.store(second, for: "test")
            #expect(try await session.renewedAuthorization(replacing: refused).accessToken == "st_2")
            #expect(transport.recordedRequests.isEmpty)
        }
    }

    @Test("A login that another process stored long ago is refreshed again")
    func refreshesExpiredStoredLogin() async throws {
        try await withTemporaryDirectoryAsync { directory in
            let store = CredentialStore(directory: directory)
            try store.store(
                StoredCredentials(accessToken: "st_1", refreshToken: "rt_1", expiresAt: .distantFuture), for: "test")
            let transport = MockTransport(responses: [Self.rotated])
            let session = try session(store, transport)
            let refused = try await session.authorization()

            _ = try expiredLogin(in: directory)
            #expect(try await session.renewedAuthorization(replacing: refused).accessToken == "st_new")
            #expect(transport.recordedRequests.first?.bodyText.contains("rt_old") == true)
        }
    }

    @Test("Waiting for another process ends")
    func waitingEnds() async throws {
        try await withTemporaryDirectoryAsync { directory in
            try await RefreshLock.withLock(in: directory) {
                await #expect(throws: CLIError.self) {
                    try await RefreshLock.withLock(in: directory, patience: .milliseconds(100)) {}
                }
            }
        }
    }
}
