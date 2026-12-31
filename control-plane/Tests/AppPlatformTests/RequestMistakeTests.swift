import AppTestSupport
import Fluent
import Foundation
import RoutingKit
import Testing
import Vapor
import VaporTesting

@testable import App

/// What a client gets for a request that can't be right: an answer that names
/// the mistake, not a 500 and not the answer to another question.
@Suite("Mistakes in requests", .serialized, .postgresFixture)
struct RequestMistakeTests {
    private struct Client {
        let app: Application
        let token: String
        let projectID: UUID
        let organizationID: UUID

        /// The status, the reason and the `Allow` header of the answer.
        func send(
            _ method: HTTPMethod, _ path: String, json: String? = nil, signedIn: Bool = true
        ) async throws -> (status: HTTPStatus, reason: String, allow: String?) {
            struct Failure: Decodable { let reason: String }
            var answer: (HTTPStatus, String, String?)?
            try await app.test(method, path) { req in
                if signedIn { req.headers.bearerAuthorization = BearerAuthorization(token: token) }
                if let json {
                    req.headers.contentType = .json
                    req.body = ByteBuffer(string: json)
                }
            } afterResponse: { res in
                let reason = (try? res.content.decode(Failure.self))?.reason ?? ""
                answer = (res.status, reason, res.headers.first(name: "Allow"))
            }
            let (status, reason, allow) = try #require(answer)
            return (status, reason, allow)
        }
    }

    private func withClient(_ test: @escaping (Client) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "mistaken", email: "mistaken@example.com", isSystemAdmin: true)
            let organization = try await builder.createOrganization(name: "Mistakes")
            try await builder.addUserToOrganization(user: user, organization: organization, role: "admin")
            user.currentOrganizationId = organization.id
            try await user.save(on: app.db)
            let project = try await builder.createProject(
                name: "Mistakes", description: "", organization: organization)
            try await test(
                Client(
                    app: app, token: try await user.generateAPIKey(on: app.db), projectID: project.requireID(),
                    organizationID: organization.requireID()))
        }
    }

    // MARK: - Filters

    @Test("A project filter that isn't a UUID is refused, also when it is empty")
    func projectFilter() async throws {
        try await withClient { client in
            for list in [
                "buckets", "dns-zones", "floating-ips", "load-balancers", "networks", "security-groups", "volumes",
            ] {
                for value in ["garbage", ""] {
                    let answer = try await client.send(.GET, "/api/\(list)?project_id=\(value)")
                    #expect(answer.status == .badRequest, "\(list) with '\(value)'")
                    #expect(answer.reason.contains("'project_id'"), "\(list): \(answer.reason)")
                }
                let good = try await client.send(.GET, "/api/\(list)?project_id=\(client.projectID)")
                #expect(good.status == .ok, "\(list): \(good.reason)")
            }
        }
    }

    @Test("Other filters with an unknown value are refused and name the parameter")
    func otherFilters() async throws {
        try await withClient { client in
            let organization = "/api/organizations/\(client.organizationID)"
            for (path, name) in [
                ("/api/volumes?type=nonsense", "type"),
                ("/api/volumes?status=nonsense", "status"),
                ("/api/quotas?level=nonsense", "level"),
                ("\(organization)/search?q=a&type=nonsense", "type"),
                ("/api/storage-devices?site_id=nonsense", "site_id"),
                ("/api/policies?where=organization/\(client.organizationID)&inherited=maybe", "inherited"),
                ("/api/policies?where=organization/\(client.organizationID)&inherited=", "inherited"),
            ] {
                let answer = try await client.send(.GET, path)
                #expect(answer.status == .badRequest, "\(path)")
                #expect(answer.reason.contains("'\(name)'"), "\(path): \(answer.reason)")
            }
            for path in [
                "/api/volumes?type=boot&status=available", "/api/quotas?level=organizational_unit",
                "\(organization)/search?q=a&type=ou",
            ] {
                let answer = try await client.send(.GET, path)
                #expect(answer.status == .ok, "\(path): \(answer.reason)")
            }
        }
    }

    @Test("A list can't start before its first row")
    func negativeOffset() async throws {
        try await withClient { client in
            for list in ["vms", "networks", "audit-events", "users"] {
                let answer = try await client.send(.GET, "/api/\(list)?offset=-1")
                #expect(answer.status == .badRequest, "\(list)")
                #expect(answer.reason.contains("'offset'"), "\(list): \(answer.reason)")
                #expect(try await client.send(.GET, "/api/\(list)?offset=0").status == .ok, "\(list)")
            }
        }
    }

    // MARK: - API keys

    @Test("A misspelled field doesn't create or change an API key")
    func misspelledRestriction() async throws {
        try await withClient { client in
            let before = try await APIKey.query(on: client.app.db).count()
            for (body, field) in [
                (#"{"name":"ci","restrictions":{"actions":["read"]}}"#, "restrictions"),
                (#"{"name":"ci","expires_in_days":1}"#, "expires_in_days"),
                (#"{"name":"ci","restriction":{"actions":["read"],"node_id":"x"}}"#, "node_id"),
            ] {
                let answer = try await client.send(.POST, "/api/api-keys", json: body)
                #expect(answer.status == .badRequest, "\(body)")
                #expect(answer.reason.contains("'\(field)'"), "\(answer.reason)")
            }
            #expect(try await APIKey.query(on: client.app.db).count() == before)

            let key = try #require(try await APIKey.query(on: client.app.db).first()?.requireID())
            let change = try await client.send(.PATCH, "/api/api-keys/\(key)", json: #"{"is_active":false}"#)
            #expect(change.status == .badRequest)
            #expect(change.reason.contains("'is_active'"))

            let good = try await client.send(
                .POST, "/api/api-keys", json: #"{"name":"ci","restriction":{"actions":["read"]},"expiresInDays":1}"#)
            #expect(good.status == .ok, "\(good.reason)")
        }
    }

    // MARK: - NUL characters

    @Test("Text with a NUL character is refused, signed in or not")
    func nulCharacter() async throws {
        try await withClient { client in
            let organization = "/api/organizations/\(client.organizationID)"
            for (method, path, body, signedIn) in [
                (HTTPMethod.POST, "\(organization)/projects", #"{"name":"a\u0000b","description":""}"#, true),
                (.POST, "\(organization)/projects", #"{"name":"ab","description":"a\u0000b"}"#, true),
                (.POST, "/api/security-groups", #"{"name":"a\u0000b","projectId":"\#(client.projectID)"}"#, true),
                (.POST, "/auth/login/begin", #"{"username":"a\u0000b"}"#, false),
                (.GET, "/api/public/sso/lookup?organization=a%00b", nil, false),
                (.GET, "\(organization)/search?q=a%00b", nil, true),
            ] {
                let answer = try await client.send(method, path, json: body, signedIn: signedIn)
                #expect(answer.status == .badRequest, "\(method) \(path) \(body ?? "")")
                #expect(answer.reason.contains("NUL"), "\(path): \(answer.reason)")
            }
        }
    }

    // MARK: - Images

    @Test("An image whose name has an unknown extension is refused")
    func imageExtension() async throws {
        try await withClient { client in
            let answer = try await client.send(
                .POST, "/api/projects/\(client.projectID)/images",
                json: #"{"name":"logo","sourceURL":"https://cloud-images.ubuntu.com/logo.png"}"#)
            #expect(answer.status == .badRequest)
            #expect(answer.reason.contains("png"), "\(answer.reason)")
        }
    }

    @Test("An image error of the server's own says nothing about the server")
    func imageServerError() {
        let error = ImageError.storageFailed("/var/lib/strato/images is full")
        #expect(error.status == .internalServerError)
        #expect(!error.reason.contains("strato"))
        #expect(error.errorDescription?.contains("/var/lib/strato/images") == true)
        #expect(ImageError.fileTooLarge(2, 1).status == .payloadTooLarge)
    }

    // MARK: - Methods

    @Test("A method that a path doesn't have gets 405 with the ones it has")
    func unknownMethod() async throws {
        try await withClient { client in
            let list = try await client.send(.DELETE, "/api/networks")
            #expect(list.status == .methodNotAllowed)
            #expect(list.allow == "GET, HEAD, POST")

            let options = try await client.send(.OPTIONS, "/api/networks")
            #expect(options.status == .methodNotAllowed)

            let one = try await client.send(.POST, "/api/api-keys/\(UUID())")
            #expect(one.status == .methodNotAllowed)
            #expect(one.allow?.contains("DELETE") == true)

            // The route of a single enrollment matches this path too.
            let install = try await client.send(.POST, "/api/agent-enrollments/install")
            #expect(install.allow == "GET, HEAD")

            // Neither a missing path nor a missing row is about the method.
            #expect(try await client.send(.GET, "/api/networks/\(UUID())").status == .notFound)
            #expect(try await client.send(.GET, "/api/api-keys/\(UUID())/nothing/here").status == .notFound)
            #expect(try await client.send(.DELETE, "/api/networks", signedIn: false).status == .unauthorized)
        }
    }

    @Test(
        "A path matches a route as the router does it",
        arguments: [
            ("api/vms", "api/vms", true), ("api/vms", "api/vms/1", false), ("api/vms/:id", "api/vms/1", true),
            ("api/vms/:id", "api/vms", false), ("scim/**", "scim/Users/1", true), ("scim/**", "scim", false),
            ("a/*/c", "a/b/c", true), ("a/*/c", "a/b/d", false),
        ])
    func routeMatching(route: String, path: String, isMatch: Bool) {
        let components = route.split(separator: "/").map { RoutingKit.PathComponent(stringLiteral: String($0)) }
        #expect(MethodNotAllowedMiddleware.matches(components, path.split(separator: "/").map(String.init)) == isMatch)
    }
}
