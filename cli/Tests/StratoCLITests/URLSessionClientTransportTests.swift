import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing

@testable import StratoCLICore

/// The one piece of hand-written URL handling left in the CLI: splicing the
/// generated client's relative path onto the context's server URL.
@Suite("URLSessionClientTransport")
struct URLSessionClientTransportTests {
    @Test("Connection errors wrapped by the client remain network failures")
    func connectionFailure() {
        let error = ClientError(
            operationID: "listVMs", operationInput: (), causeDescription: "Transport threw an error.",
            underlyingError: URLError(.cannotConnectToHost))
        guard case .network(let detail) = CLIError.from(error) else {
            Issue.record("Expected a network error")
            return
        }
        #expect(!detail.isEmpty)
    }

    @Test(
        "The operation's path and query join the server URL, whose own prefix and query stay",
        arguments: [
            ("https://strato.example.com", "/api/vms?limit=500", "https://strato.example.com/api/vms?limit=500"),
            ("https://example.com/strato", "/api/vms", "https://example.com/strato/api/vms"),
            ("https://strato.example.com/", "/api/vms", "https://strato.example.com/api/vms"),
            (
                "https://strato.example.com/?tenant=acme", "/api/vms?limit=500",
                "https://strato.example.com/api/vms?tenant=acme&limit=500"
            ),
        ])
    func operationURL(server: String, path: String, expected: String) throws {
        let url = try URLSessionClientTransport.url(
            baseURL: try #require(URL(string: server)),
            request: HTTPRequest(method: .get, scheme: nil, authority: nil, path: path))
        #expect(url.absoluteString == expected)
    }
}
