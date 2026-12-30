import AppTestSupport
import Fluent
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// Announcing a project's private subnets at a BGP site (STR-448).
@Suite("Network announcements", .serialized, .postgresFixture)
struct NetworkAnnouncementTests {
    private struct ErrorBody: Content { let reason: String }

    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let organization: Organization
        let project: Project
        let otherProject: Project
        let site: Site
        let owner: User
        let adminToken: String
        /// For `owner`, who administers both projects, but not the platform.
        let ownerToken: String

        func send(
            _ method: HTTPMethod, _ path: String, token: String? = nil, body: some Content
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            try await app.test(method, "/api/\(path)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? adminToken)
                try req.content.encode(body)
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        func network(
            _ name: String, _ subnet: String?, _ subnet6: String? = nil, in project: Project? = nil,
            externalAccess: Bool = true
        ) async throws -> UUID {
            let response = try await send(
                .POST, "networks",
                body: CreateNetworkRequest(
                    name: name, subnet: subnet, subnet6: subnet6, ipv6Enabled: subnet6 != nil,
                    projectId: try (project ?? self.project).requireID(), externalAccess: externalAccess,
                    siteId: site.requireID()))
            try #require(response.status == .created || response.status == .ok, "\(response.body.string)")
            return try #require(try response.content.decode(NetworkResponse.self).id)
        }

        func announce(
            _ network: UUID, _ kind: NetworkAnnouncementKind? = .routes, token: String? = nil
        ) async throws -> TestingHTTPResponse {
            try await send(
                .PUT, "networks/\(network)/announcement", token: token, body: SetNetworkAnnouncementRequest(type: kind))
        }

        func setRange(_ cidr: String?, _ cidr6: String? = nil) async throws -> TestingHTTPResponse {
            try await send(
                .PUT, "sites/\(site.requireID())/uplink-addresses",
                body: UpdateSiteUplinkAddressesRequest(cidr: cidr, cidr6: cidr6))
        }

        func setType(_ kind: SiteUplinkKind) async throws {
            let site = try #require(try await Site.find(site.requireID(), on: app.db))
            site.uplinkType = kind
            site.uplinkGateway = "203.0.113.1/24"
            site.uplinkSharedAddress = kind == .peered ? "192.168.50.100" : nil
            site.uplinkPeerSecret = kind == .peered ? "unused" : nil
            try await site.save(on: app.db)
        }

        func desired() async throws -> [SiteUplinkAnnouncedNetwork] {
            let site = try await SiteUplinkService.desired(
                siteID: site.requireID(), secrets: app.secretsEncryption, on: app.db)
            try site?.validateProtocol()
            return try #require(site).announcedNetworks.values
        }

        func address(of project: Project) async throws -> SiteUplinkAddress {
            try #require(
                try await SiteUplinkAddress.query(on: app.db).filter(\.$project.$id == project.requireID()).first())
        }

        func generation(_ network: UUID) async throws -> Int64? {
            try await LogicalNetwork.find(network, on: app.db)?.generation
        }
    }

    /// A BGP site with a range of uplink addresses for both families.
    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            app.acceptsOlderRules = true
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "announce-admin", email: "announce@example.com", isSystemAdmin: true)
            let owner = try await builder.createUser(username: "announce-owner", email: "owner@example.com")
            let organization = try await builder.createOrganization(name: "Announce")
            try await builder.addUserToOrganization(user: owner, organization: organization, role: "admin")
            let site = try await builder.createSite(
                name: "Announce site", organizationScope: .organization(organization.requireID()))
            let fixture = Fixture(
                app: app, builder: builder, organization: organization,
                project: try await builder.createProject(name: "A", description: "", organization: organization),
                otherProject: try await builder.createProject(name: "B", description: "", organization: organization),
                site: site, owner: owner, adminToken: try await admin.generateAPIKey(on: app.db),
                ownerToken: try await owner.generateAPIKey(on: app.db))
            try await fixture.setType(.bgp)
            #expect(try await fixture.setRange("203.0.113.16/28", "2001:db8::40/122").status == .ok)
            try await test(fixture)
        }
    }

    private func expectRefusal(_ response: TestingHTTPResponse, _ text: String) throws {
        #expect(response.status == .conflict, "\(response.body.string)")
        let reason = try response.content.decode(ErrorBody.self).reason
        #expect(reason.contains(text), "\(reason)")
    }

    @Test("A network without IPv4 is announced over IPv6, if the site has an uplink for it")
    func ipv6Only() async throws {
        try await withFixture { fixture in
            let network = try await fixture.network("six", nil, "fd20::/64")
            try expectRefusal(try await fixture.announce(network), "only IPv6")

            let site = try #require(try await Site.find(fixture.site.requireID(), on: fixture.app.db))
            site.uplinkGateway6 = "2001:db8:1::1/64"
            try await site.save(on: fixture.app.db)
            let response = try await fixture.announce(network)
            #expect(response.status == .ok, "\(response.body.string)")
            let sent = try #require(try await fixture.desired().first)
            #expect(sent.subnet.isEmpty && sent.subnet6 == "fd20::/64")
            #expect(sent.nextHop6 == (try await fixture.address(of: fixture.project).address6))

            // Losing the IPv6 uplink would silently withdraw its only route.
            try expectRefusal(try await fixture.setRange("203.0.113.16/28"), "'six', which has only IPv6")
            try expectRefusal(
                try await fixture.send(
                    .PUT, "sites/\(fixture.site.requireID())/uplink",
                    body: UpdateSiteUplinkRequest(type: .bgp, gateway: "203.0.113.1/24", asNumber: 64512)),
                "Turn off the announcement of those networks first")
            #expect(try await fixture.desired().count == 1)
        }
    }

    @Test("An announced network reaches the site's agents, and leaves again when it is turned off")
    func turnsOnAndOff() async throws {
        try await withFixture { fixture in
            let network = try await fixture.network("web", "10.20.0.0/24", "fd20::/64")
            let other = try await fixture.network("db", "10.30.0.0/24", in: fixture.otherProject)
            #expect(try await fixture.desired().isEmpty)
            let generation = try #require(try await fixture.generation(network))

            let response = try await fixture.announce(network)
            #expect(response.status == .ok, "\(response.body.string)")
            #expect(try response.content.decode(NetworkResponse.self).announcement == .routes)
            #expect(try await fixture.generation(network) == generation + 1)
            let address = try await fixture.address(of: fixture.project)
            let expected = SiteUplinkAnnouncedNetwork(
                networkId: network, type: .routes, routeTable: 10001, subnet: "10.20.0.0/24",
                nextHop: address.address, subnet6: "fd20::/64", nextHop6: address.address6)
            #expect(try await fixture.desired() == [expected])

            // Another project gets a table of its own.
            #expect(try await fixture.announce(other).status == .ok)
            #expect(Set(try await fixture.desired().map(\.routeTable)) == [10001, 10002])

            // The same again changes nothing.
            #expect(try await fixture.announce(network).status == .ok)
            #expect(try await fixture.generation(network) == generation + 1)

            #expect(try await fixture.announce(network, nil).status == .ok)
            #expect(try await fixture.desired().map(\.networkID) == [other.uuidString])
            func audited(_ type: AuditEventType) async throws -> Int {
                try await AuditEvent.query(on: fixture.app.db).filter(\.$eventType == type.rawValue)
                    .filter(\.$resourceID == network.uuidString).count()
            }
            #expect(try await audited(.networkAnnouncementEnabled) == 1)
            #expect(try await audited(.networkAnnouncementDisabled) == 1)

            // The table stays the project's.
            #expect(try await fixture.announce(network).status == .ok)
            #expect(try await fixture.desired().contains(expected))
        }
    }

    @Test("A host with an agent that is too old keeps the site from announcing a network")
    func refusesOldAgents() async throws {
        try await withFixture { fixture in
            let network = try await fixture.network("web", "10.20.0.0/24")
            let capabilities = [AgentProtocolCompatibility.siteUplink, AgentProtocolCompatibility.peeredSite]
            _ = try await fixture.builder.registerAgent(
                on: fixture.app, named: "old-host", protocolCapabilities: capabilities,
                siteID: fixture.site.requireID())
            let response = try await fixture.announce(network, token: fixture.adminToken)
            try expectRefusal(response, "too old to announce networks")
            #expect(!response.body.string.contains("old-host"))
            #expect(try await fixture.desired().isEmpty)
            let site = try await SiteUplinkService.response(for: fixture.site.requireID(), on: fixture.app.db)
            #expect(site.warnings.contains { $0.contains("too old for a BGP site") && $0.contains("old-host") })

            _ = try await fixture.builder.registerAgent(
                on: fixture.app, named: "old-host",
                protocolCapabilities: capabilities + [AgentProtocolCompatibility.bgpSite],
                siteID: fixture.site.requireID())
            #expect(try await fixture.announce(network).status == .ok)
        }
    }

    @Test("Route tables stay clear of those of the DNS resolvers")
    func routeTables() {
        #expect(NetworkAnnouncementService.routeTables.upperBound < NetworkResolverEndpoint.routingTable(forIndex: 0))
    }

    @Test("A range that another project announces is refused, without saying whose it is")
    func refusesOverlap() async throws {
        try await withFixture { fixture in
            let first = try await fixture.network("secret-name", "10.20.0.0/16", "fd20::/64")
            let second = try await fixture.network("web", "10.20.7.0/24", in: fixture.otherProject)
            let third = try await fixture.network("web6", "10.99.0.0/24", "fd20::/64", in: fixture.otherProject)
            #expect(try await fixture.announce(first).status == .ok)
            for network in [second, third] {
                let response = try await fixture.announce(network)
                try expectRefusal(response, "which the site already announces for a network of another project")
                #expect(!response.body.string.contains("secret-name"))
            }
            #expect(try await fixture.desired().count == 1)
            #expect(try await LogicalNetwork.find(second, on: fixture.app.db)?.announcement == nil)

            #expect(try await fixture.announce(first, nil).status == .ok)
            #expect(try await fixture.announce(second).status == .ok)
        }
    }

    @Test("Two projects that ask for the same range at once can't both get it")
    func concurrentOverlap() async throws {
        try await withFixture { fixture in
            let networks = [
                try await fixture.network("a", "10.20.0.0/24"),
                try await fixture.network("b", "10.20.0.0/24", in: fixture.otherProject),
            ]
            let db = fixture.app.db
            let results = await withTaskGroup(of: Bool.self) { group in
                for network in networks {
                    group.addTask {
                        let result = try? await DatabaseTransactionRetry.run(on: db) { db in
                            try await NetworkAnnouncementService.set(.routes, networkID: network, on: db).changed
                        }
                        return result == true
                    }
                }
                return await group.reduce(into: []) { $0.append($1) }
            }
            #expect(results.filter { $0 }.count == 1)
            #expect(try await fixture.desired().count == 1)
        }
    }

    @Test("Only a private range behind a router with its own uplink address, at a BGP site, can be announced")
    func requirements() async throws {
        try await withFixture { fixture in
            try expectRefusal(
                try await fixture.announce(fixture.network("inside", "10.1.0.0/24", externalAccess: false)),
                "has no external access")
            try expectRefusal(
                try await fixture.announce(fixture.network("public", "198.51.100.0/24")), "not a private range")
            try expectRefusal(
                try await fixture.announce(fixture.network("public6", "10.2.0.0/24", "2001:db8:7::/64")),
                "2001:db8:7::/64 is not a private range")

            // The site can use private ranges outside too.
            let network = try await fixture.network("web", "10.20.0.0/24")
            let pool = FloatingIPPool(
                name: "private", cidr: "10.20.0.128/25", gateway: nil, siteID: try fixture.site.requireID(),
                organizationScope: try #require(fixture.site.organizationScope))
            try await pool.save(on: fixture.app.db)
            try expectRefusal(try await fixture.announce(network), "10.20.0.128/25, which the site uses")
            try await pool.delete(on: fixture.app.db)

            for kind in [SiteUplinkKind.lan, .peered] {
                try await fixture.setType(kind)
                try expectRefusal(try await fixture.announce(network), "Only a site of type BGP")
            }
            try await fixture.setType(.bgp)
            #expect(try await fixture.setRange(nil).status == .ok)
            try expectRefusal(try await fixture.announce(network), "no range of uplink addresses")
        }
    }

    @Test("What an announced network depends on can't change under it")
    func guardsChanges() async throws {
        try await withFixture { fixture in
            let network = try await fixture.network("web", "10.20.0.0/24")
            #expect(try await fixture.announce(network).status == .ok)
            for change in [
                UpdateNetworkRequest(subnet: "10.21.0.0/24", gateway: "10.21.0.1"),
                UpdateNetworkRequest(subnet6: "fd20::/64"), UpdateNetworkRequest(externalAccess: false),
            ] {
                try expectRefusal(
                    try await fixture.send(.PUT, "networks/\(network)", body: change), "Turn that off before")
            }
            #expect(
                try await fixture.send(.PUT, "networks/\(network)", body: UpdateNetworkRequest(name: "www")).status
                    == .ok)

            let turnOff = "Turn off the announcement of those networks first"
            try expectRefusal(try await fixture.setRange(nil), turnOff)
            try expectRefusal(try await fixture.setRange("10.20.0.16/28"), turnOff)
            try expectRefusal(
                try await fixture.send(
                    .PUT, "sites/\(fixture.site.requireID())/uplink",
                    body: UpdateSiteUplinkRequest(type: .lan, gateway: "203.0.113.1/24")), turnOff)
            let pool = CreateFloatingIPPoolRequest(
                name: "outside", cidr: "10.0.0.0/8", gateway: nil, siteId: try fixture.site.requireID(),
                organizationId: try fixture.organization.requireID(), organizationalUnitId: nil)
            try expectRefusal(try await fixture.send(.POST, "floating-ip-pools", body: pool), turnOff)
            #expect(try await FloatingIPPool.query(on: fixture.app.db).count() == 0)
        }
    }

    @Test("A project keeps its table when its address changes, and IPv6 goes out only with a next hop")
    func rangeChange() async throws {
        try await withFixture { fixture in
            let network = try await fixture.network("web", "10.20.0.0/24", "fd20::/64")
            #expect(try await fixture.announce(network).status == .ok)
            #expect(try await fixture.setRange("203.0.113.32/28").status == .ok)
            let moved = try #require(try await fixture.desired().first)
            #expect(moved.routeTable == 10001 && moved.nextHop.hasPrefix("203.0.113.3"))
            #expect(moved.optionalSubnet6 == nil && moved.optionalNextHop6 == nil)

            #expect(try await fixture.send(.DELETE, "networks/\(network)", body: [String: String]()).status.code < 300)
            #expect(try await fixture.desired().isEmpty)
        }
    }

    @Test("A project's administrators can't let themselves announce, and whoever runs the site can let them")
    func permission() async throws {
        try await withFixture { fixture in
            let network = try await fixture.network("web", "10.20.0.0/24")
            #expect(try await fixture.announce(network, token: fixture.ownerToken).status == .forbidden)
            #expect(try await fixture.desired().isEmpty)
            #expect(try await fixture.announce(UUID()).status == .notFound)

            // A policy of the project's own reaches its networks, not the site.
            let project = try fixture.project.requireID().uuidString.lowercased()
            let person = try fixture.owner.requireID().uuidString.lowercased()
            let policy = try await fixture.send(
                .POST, "iam/policies",
                body: PolicyController.CreatePolicyRequest(
                    name: "self-service", description: nil, ownerType: .project,
                    ownerId: fixture.project.requireID(),
                    cedarText: """
                        permit (principal == User::"\(person)", action == Action::"network:announce",
                            resource in Project::"\(project)");
                        """,
                    enabled: true, id: nil))
            try #require(policy.status == .created, "\(policy.body.string)")
            let refused = try await fixture.announce(network, token: fixture.ownerToken)
            #expect(refused.status == .forbidden)
            #expect(refused.body.string.contains("site"))

            let role = try await fixture.send(
                .POST, "iam/roles",
                body: RoleController.CreateRoleRequest(
                    name: "announcer", description: "", ownerType: .organization,
                    ownerId: fixture.organization.requireID(), actions: ["network:read", "network:announce"],
                    cedarText: nil, id: nil))
            try #require(role.status == .created, "\(role.body.string)")
            try await RoleBindingService.grant(
                principalType: .user, principalID: fixture.owner.requireID(),
                roleID: role.content.decode(RoleController.RoleDTO.self).id, nodeType: .project,
                nodeID: fixture.project.requireID(), createdBy: nil, on: fixture.app.db)
            #expect(try await fixture.announce(network, token: fixture.ownerToken).status == .forbidden)
            try await RoleBindingService.grant(
                principalType: .user, principalID: fixture.owner.requireID(),
                roleID: role.content.decode(RoleController.RoleDTO.self).id, nodeType: .site,
                nodeID: fixture.site.requireID(), createdBy: nil, on: fixture.app.db)
            #expect(try await fixture.announce(network, token: fixture.ownerToken).status == .ok)
        }
    }
}
