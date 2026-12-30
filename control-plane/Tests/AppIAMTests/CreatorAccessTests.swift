import AppTestSupport
import Fluent
import Testing
import Vapor
import VaporTesting

@testable import App

/// STR-582: creating something inside a project gives its creator no role on
/// it. They reach it through their role on the project, and stop reaching it
/// when that role ends.
///
/// Snapshots, clones and forks need a host to accept them, so their suites
/// check on their own that creating one grants nothing.
@Suite("Creator Access", .serialized, .postgresFixture)
struct CreatorAccessTests {
    private struct Created: Content {
        struct Resource: Content { let id: UUID }
        let id: UUID?
        let resource: Resource?
    }

    private struct Client {
        let app: Application
        let token: String

        /// Post a create and return the path that reads the new resource.
        func create(_ path: String, _ body: some Content) async throws -> String {
            var id: UUID?
            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(body)
            } afterResponse: { res in
                #expect((200..<300).contains(res.status.code), "\(path): \(res.status) \(res.body.string)")
                let created = try res.content.decode(Created.self)
                id = created.id ?? created.resource?.id
            }
            return "\(path)/\(try #require(id))"
        }

        func status(_ method: HTTPMethod, _ path: String) async throws -> HTTPStatus {
            var status = HTTPStatus.internalServerError
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                status = res.status
            }
            return status
        }
    }

    /// Everything a project editor can create without a host, as the paths
    /// that read each one.
    private func createOneOfEach(
        as client: Client, in home: ProjectFixture, builder: TestDataBuilder
    ) async throws -> [String] {
        let projectID = try home.project.requireID()
        let site = try await builder.placementSite(for: home.project)
        let networkID = try await builder.createNetwork(project: home.project, site: site).requireID()
        let image = try await builder.createImage(project: home.project, uploadedBy: home.user)
        let pool = FloatingIPPool(
            name: "edge", cidr: "203.0.113.0/29", gateway: "203.0.113.1", siteID: try site.requireID(),
            organizationScope: .organization(try home.organization.requireID()))
        try await pool.save(on: client.app.db)

        let base = "/api/projects/\(projectID)"
        let account = try await client.create("\(base)/service-accounts", ["name": "made-account"])
        let accountID = try #require(account.split(separator: "/").last)
        return [
            try await client.create(
                "/api/vms",
                [
                    "name": "made-vm", "imageId": try image.requireID().uuidString,
                    "projectId": projectID.uuidString, "networkName": "default",
                ]),
            try await client.create(
                "/api/sandboxes",
                ["name": "made-sandbox", "image": "ghcr.io/acme/worker:v1", "projectId": projectID.uuidString]),
            try await client.create(
                "/api/volumes",
                CreateVolumeRequest(
                    name: "made-volume", description: nil, projectId: projectID, environment: nil, sizeGB: 1,
                    format: nil, volumeType: nil, sourceImageId: nil, iopsTotal: nil, bpsTotal: nil)),
            try await client.create(
                "/api/networks",
                CreateNetworkRequest(
                    name: "made-network", subnet: "10.90.0.0/24", projectId: projectID,
                    siteId: try site.requireID())),
            try await client.create(
                "/api/security-groups", CreateSecurityGroupRequest(name: "made-group", projectId: projectID)),
            try await client.create(
                "/api/dns-zones", CreateDNSZoneRequest(name: "made.internal", projectId: projectID)),
            try await client.create(
                "/api/floating-ips", CreateFloatingIPRequest(poolId: try pool.requireID(), projectId: projectID)),
            try await client.create(
                "/api/load-balancers",
                CreateLoadBalancerRequest(
                    name: "made-balancer", projectId: projectID, logicalNetworkId: networkID, protocol: .tcp,
                    healthCheck: nil)),
            try await client.create("\(base)/images", ["name": "made-image"]),
            "/api/service-accounts/\(accountID)",
        ]
    }

    @Test("A project editor uses what they create until they leave the project")
    func accessFollowsTheProjectRole() async throws {
        try await withProjectApp(prefix: "creator") { app, builder, home in
            let projectID = try home.project.requireID()
            let editor = try await builder.createUser(username: "maker", email: "maker@example.com")
            try await builder.addUserToOrganization(user: editor, organization: home.organization, role: "member")
            editor.currentOrganizationId = try home.organization.requireID()
            try await editor.save(on: app.db)
            try await RoleBindingService.grant(
                principalType: .user, principalID: try editor.requireID(), role: .editor,
                nodeType: .project, nodeID: projectID, createdBy: nil, on: app.db)
            let client = Client(app: app, token: try await editor.generateAPIKey(on: app.db))

            let paths = try await createOneOfEach(as: client, in: home, builder: builder)
            // A VM brings its boot volume along, so this covers that row too.
            #expect(try await Volume.query(on: app.db).filter(\.$volumeType == .boot).count() == 1)
            #expect(try await grantsOnSingleResources(on: app.db) == [])
            for path in paths {
                #expect(try await client.status(.GET, path) == .ok, "\(path) while an editor")
            }
            let group = try #require(paths.first { $0.contains("security-groups") })
            #expect(try await client.status(.DELETE, group).code < 300)

            let admin = Client(app: app, token: home.token)
            let policy = try #require(
                try await RoleBinding.query(on: app.db).filter(\.$nodeID == projectID)
                    .filter(\.$principalID == editor.requireID()).first()?.policyID)
            #expect(try await admin.status(.DELETE, "/api/policies/\(policy)") == .noContent)
            for path in paths where path != group {
                let read = try await client.status(.GET, path)
                #expect(read == .forbidden || read == .notFound, "\(path) after leaving: \(read)")
                let delete = try await client.status(.DELETE, path)
                #expect(delete == .forbidden || delete == .notFound, "DELETE \(path) after leaving: \(delete)")
            }
        }
    }
}
