import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Tests for the project-scoped network management API (`/api/networks`):
/// listing (scoped to the caller's projects), creation with CIDR/gateway
/// validation and per-project name uniqueness, update guards while a network is
/// in use, and the delete-in-use protections.
@Suite("Network Controller Tests", .serialized, .postgresFixture)
final class NetworkControllerTests {

    fileprivate static let fixtureSiteID = UUID(uuidString: "00000000-0000-4000-8000-000000000765")!

    private func withNetworkTestApp(
        _ test: (Application, User, Project, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "netuser",
                email: "net@example.com",
                displayName: "Network User",
                isSystemAdmin: false
            )
            let org = try await builder.createOrganization(name: "Network Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)

            let project = try await builder.createProject(
                name: "Network Project",
                description: "Project for network tests",
                organization: org
            )
            let site = Site(
                id: Self.fixtureSiteID,
                name: "Network Test Site",
                organizationScope: .organization(try org.requireID()))
            try await site.save(on: app.db)
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, user, project, token)

        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    // MARK: - List

    @Test("GET /api/networks lists the networks of the caller's projects, and project_id narrows it to one")
    func listScopesToProject() async throws {
        try await withNetworkTestApp { app, user, project, token in
            // Two projects may share a network name.
            let builder = TestDataBuilder(db: app.db)
            let otherProject = try await builder.createProject(
                name: "Other Project",
                description: "another project of the caller's",
                organization: try await Organization.find(user.currentOrganizationId, on: app.db)
            )
            let mine = try await builder.createNetwork(
                name: "shared-name", project: project, subnet: "10.8.0.0/24", gateway: "10.8.0.1")
            let other = try await builder.createNetwork(
                name: "shared-name", project: otherProject, subnet: "10.9.0.0/24", gateway: "10.9.0.1")

            for (query, expected) in [("", [mine, other]), ("?project_id=\(project.id!)", [mine])] {
                try await app.test(.GET, "/api/networks\(query)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                    let items = try res.content.decode(PagedResponse<NetworkResponse>.self).items
                    #expect(Set(items.map(\.id)) == Set(expected.map(\.id)), "\(query)")
                    #expect(items.first { $0.id == mine.id }?.projectId == project.id)
                    #expect(items.allSatisfy { $0.name == "shared-name" })
                }
            }
        }
    }

    @Test("GET /api/networks?project_id denied when no binding grants project read (403)")
    func listDeniedForInaccessibleProject() async throws {
        try await withNetworkTestApp { app, _, project, _ in
            // A bare org member: membership grants org:read + project:create
            // only, so the project_id filter's view_project check denies.
            let member = try await TestDataBuilder(db: app.db).createUser(
                username: "net-member", email: "net-member@example.com")
            let memberToken = try await member.generateAPIKey(on: app.db)

            try await app.test(.GET, "/api/networks?project_id=\(project.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: memberToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    // MARK: - Create

    @Test("A project quota bounds its use of the fleet-wide resolver pool")
    func projectQuotaProtectsFleetResolverPool() async throws {
        try await withNetworkTestApp { app, user, project, token in
            let builder = TestDataBuilder(db: app.db)
            let organization = try #require(
                try await Organization.find(user.currentOrganizationId, on: app.db))
            let site = Site(
                name: "Quota Resolver Site",
                organizationScope: .organization(try organization.requireID()))
            try await site.save(on: app.db)
            let siteID = try site.requireID()
            let quota = try await builder.createResourceQuota(
                name: "one-network", maxNetworks: 1, project: project)

            var admitted: NetworkResponse?
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "admitted", subnet: "10.201.0.0/24", projectId: project.id!,
                        siteId: siteID))
            } afterResponse: { res in
                #expect(res.status == .ok)
                admitted = try res.content.decode(NetworkResponse.self)
            }
            let admittedID = try #require(admitted?.id)
            let admittedIndex = try #require(
                await LogicalNetwork.find(admittedID, on: app.db)?.resolverIndex)

            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "refused", subnet: "10.202.0.0/24", projectId: project.id!,
                        siteId: siteID))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
                #expect(res.body.string.contains("Quota 'one-network' exceeded"))
            }
            #expect(
                try await LogicalNetwork.query(on: app.db).filter(\.$name == "refused").first() == nil,
                "a refused create must persist neither a network nor a resolver index")

            let otherProject = try await builder.createProject(
                name: "Other resolver tenant", description: "cross-tenant check",
                organization: organization)
            var other: NetworkResponse?
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "other-tenant", subnet: "10.203.0.0/24",
                        projectId: try otherProject.requireID(), siteId: siteID))
            } afterResponse: { res in
                #expect(res.status == .ok)
                other = try res.content.decode(NetworkResponse.self)
            }
            let otherID = try #require(other?.id)
            let otherIndex = try #require(
                await LogicalNetwork.find(otherID, on: app.db)?.resolverIndex)
            #expect(otherIndex == admittedIndex + 1, "the refusal did not consume a fleet-wide index")

            try await app.test(.GET, "/api/quotas/\(try quota.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let response = try res.content.decode(ResourceQuotaResponse.self)
                #expect(response.usage.networkCount == 1)
            }

            try await app.test(.GET, "/api/quotas/\(try quota.requireID())/usage") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let usage = try res.content.decode(QuotaUsageResponse.self)
                #expect(usage.reserved.networks == 1)
                #expect(usage.actual.networks == 1)
            }

            try await app.test(.DELETE, "/api/networks/\(admittedID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            let afterDelete = try #require(try await ResourceQuota.find(quota.id, on: app.db))
            #expect(afterDelete.networkCount == 0)
            try await QuotaEnforcementService.resyncReservations(afterDelete, on: app.db)
            #expect(afterDelete.networkCount == 0, "the released count survives a canonical resync")
        }
    }

    @Test("A network with an IPv4 subnet gets its first host as the gateway, and a generated ULA /64")
    func createValidNetwork() async throws {
        try await withNetworkTestApp { app, _, project, token in
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "app-net", subnet: "10.20.0.0/24", gateway: nil, projectId: project.id!))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let network = try res.content.decode(NetworkResponse.self)
                #expect(network.name == "app-net")
                #expect(network.subnet == "10.20.0.0/24")
                #expect(network.gateway == "10.20.0.1")
                #expect(network.projectId == project.id)
                #expect(network.attachedInterfaceCount == 0)
                let subnet6 = try #require(network.subnet6)
                // RFC 4193 ULA: fd-prefixed, canonical, and always a /64.
                #expect(subnet6.hasPrefix("fd"))
                #expect(subnet6.hasSuffix("::/64"))
                let gateway6 = try #require(network.gateway6)
                #expect(gateway6 == subnet6.replacingOccurrences(of: "::/64", with: "::1"))
            }

            let persisted = try await LogicalNetwork.query(on: app.db)
                .filter(\.$name == "app-net").first()
            #expect(persisted != nil)
        }
    }

    // MARK: - IPv6 without IPv4

    private struct ErrorBody: Content { let reason: String }

    private func send(
        _ method: HTTPMethod, _ path: String, token: String, body: some Content, in app: Application
    ) async throws -> TestingHTTPResponse {
        var response: TestingHTTPResponse?
        try await app.test(method, "/api/networks" + path) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            try req.content.encode(body)
        } afterResponse: {
            response = $0
        }
        return try #require(response)
    }

    @Test("A new network has a generated ULA /64 and no IPv4 unless a subnet is given")
    func createIPv6Only() async throws {
        try await withNetworkTestApp { app, _, project, token in
            let created = try await send(
                .POST, "", token: token, body: CreateNetworkRequest(name: "six", projectId: project.id!), in: app)
            #expect(created.status == .ok, "\(created.body.string)")
            let network = try created.content.decode(NetworkResponse.self)
            #expect(network.subnet == nil && network.gateway == nil)
            #expect(!created.body.string.contains(#""subnet":"#))
            #expect(network.subnet6?.hasPrefix("fd") == true && network.gateway6?.hasSuffix("::1") == true)

            let own = try await send(
                .POST, "", token: token,
                body: CreateNetworkRequest(name: "own", subnet6: "2001:db8:5:7::/64", projectId: project.id!), in: app)
            #expect(try own.content.decode(NetworkResponse.self).subnet6 == "2001:db8:5:7::/64")

            let id = try #require(network.id)
            let stored = try #require(try await LogicalNetwork.find(id, on: app.db))
            #expect(stored.routerMAC == NetworkRouterMAC.make(networkId: id))
        }
    }

    @Test("A network needs a subnet of some family, and an IPv4 gateway needs an IPv4 subnet")
    func createWithoutAnySubnet() async throws {
        try await withNetworkTestApp { app, _, project, token in
            let requests = [
                CreateNetworkRequest(name: "none", ipv6Enabled: false, projectId: project.id!),
                CreateNetworkRequest(name: "gateway", gateway: "10.0.0.1", projectId: project.id!),
            ]
            for request in requests {
                let response = try await send(.POST, "", token: token, body: request, in: app)
                #expect(response.status == .badRequest, "\(response.body.string)")
                #expect(try response.content.decode(ErrorBody.self).reason.contains("IPv4 subnet"))
            }
            // The database holds the same line.
            await #expect(throws: (any Error).self) {
                try await LogicalNetwork(
                    name: "none", subnet: nil, gateway: nil, projectID: project.id!, siteID: Self.fixtureSiteID
                ).save(on: app.db)
            }
        }
    }

    @Test("IPv4 can be added to a network in use, whose router keeps its MAC, but IPv6 can't be its last loss")
    func addIPv4ToNetworkInUse() async throws {
        try await withNetworkTestApp { app, _, project, token in
            let network = try await send(
                .POST, "", token: token, body: CreateNetworkRequest(name: "six", projectId: project.id!), in: app
            ).content.decode(NetworkResponse.self)
            let id = try #require(network.id)
            let refused = try await send(
                .PUT, "/\(id)", token: token, body: UpdateNetworkRequest(ipv6Enabled: false), in: app)
            #expect(refused.status == .conflict, "\(refused.body.string)")
            for subnet in ["10.44.0.0", "nonsense", ""] {
                let invalid = try await send(
                    .PUT, "/\(id)", token: token, body: UpdateNetworkRequest(subnet: subnet), in: app)
                #expect(invalid.status == .badRequest, "\(subnet): \(invalid.body.string)")
            }

            let vm = try await TestDataBuilder(db: app.db).createVM(name: "six-vm", project: project)
            try await VMNetworkInterface(
                vmID: vm.id!, logicalNetworkID: id, macAddress: MACAllocator.generateCandidate().description
            ).save(on: app.db)
            let before = try #require(try await LogicalNetwork.find(id, on: app.db))
            let response = try await send(
                .PUT, "/\(id)", token: token, body: UpdateNetworkRequest(subnet: "10.44.0.0/24"), in: app)
            #expect(response.status == .ok, "\(response.body.string)")
            let grown = try response.content.decode(NetworkResponse.self)
            #expect(grown.subnet == "10.44.0.0/24" && grown.gateway == "10.44.0.1")
            #expect(grown.subnet6 == network.subnet6)
            let after = try #require(try await LogicalNetwork.find(id, on: app.db))
            #expect(after.routerMAC == before.routerMAC && after.routerMAC != nil)
            #expect(after.generation == before.generation + 1)

            // Once there, it is guarded like any other IPv4 subnet.
            let moved = try await send(
                .PUT, "/\(id)", token: token, body: UpdateNetworkRequest(subnet: "10.45.0.0/24"), in: app)
            #expect(moved.status == .conflict)
            // And it still can't overlap a sibling.
            let sibling = try await send(
                .POST, "", token: token, body: CreateNetworkRequest(name: "other", projectId: project.id!), in: app
            ).content.decode(NetworkResponse.self)
            let overlap = try await send(
                .PUT, "/\(#require(sibling.id))", token: token, body: UpdateNetworkRequest(subnet: "10.44.0.0/16"),
                in: app)
            #expect(overlap.status == .conflict)
        }
    }

    @Test("A site with an agent that can't route IPv6 alone takes only networks with IPv4")
    func olderAgentRefusesIPv6Only() async throws {
        try await withNetworkTestApp { app, _, project, token in
            let builder = TestDataBuilder(db: app.db)
            let current = [AgentProtocolCompatibility.ipv6OnlyNetworks]
            _ = try await builder.registerAgent(
                on: app, named: "new-host", protocolCapabilities: current, siteID: Self.fixtureSiteID)
            _ = try await builder.registerAgent(on: app, named: "old-host", siteID: Self.fixtureSiteID)
            func create(_ name: String, _ subnet: String? = nil) async throws -> TestingHTTPResponse {
                try await send(
                    .POST, "", token: token,
                    body: CreateNetworkRequest(name: name, subnet: subnet, projectId: project.id!), in: app)
            }
            let refused = try await create("six")
            #expect(refused.status == .conflict)
            let reason = try refused.content.decode(ErrorBody.self).reason
            #expect(reason.contains("old-host") && !reason.contains("new-host"))
            #expect(try await create("four", "10.60.0.0/24").status == .ok)

            _ = try await builder.registerAgent(
                on: app, named: "old-host", protocolCapabilities: current, siteID: Self.fixtureSiteID)
            #expect(try await create("six").status == .ok)
        }
    }

    @Test("POST /api/networks accepts an explicit IPv6 /64 and defaults its gateway")
    func createWithExplicitSubnet6() async throws {
        try await withNetworkTestApp { app, _, project, token in
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "explicit6-net", subnet: "10.22.0.0/24", gateway: nil,
                        subnet6: "FD00:AB:CD:12:0:0:0:0/64", projectId: project.id!))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let network = try res.content.decode(NetworkResponse.self)
                // Canonicalized before storage.
                #expect(network.subnet6 == "fd00:ab:cd:12::/64")
                #expect(network.gateway6 == "fd00:ab:cd:12::1")
            }
        }
    }

    @Test("POST /api/networks with ipv6Enabled=false creates a v4-only network")
    func createV4Only() async throws {
        try await withNetworkTestApp { app, _, project, token in
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "v4only-net", subnet: "10.23.0.0/24", gateway: nil,
                        ipv6Enabled: false, projectId: project.id!))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let network = try res.content.decode(NetworkResponse.self)
                #expect(network.subnet6 == nil)
                #expect(network.gateway6 == nil)
            }

            // subnet6 combined with the opt-out is contradictory → 400.
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "contradiction-net", subnet: "10.24.0.0/24", gateway: nil,
                        subnet6: "fd00:1::/64", ipv6Enabled: false, projectId: project.id!))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("POST /api/networks rejects non-/64 and non-routable IPv6 subnets (400)")
    func createRejectsInvalidSubnet6() async throws {
        try await withNetworkTestApp { app, _, project, token in
            for subnet6 in ["fd00:1::/48", "fd00:1::/80", "ff02::/64", "fe80::/64", "::/64", "junk"] {
                try await app.test(.POST, "/api/networks") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        CreateNetworkRequest(
                            name: "bad6-net", subnet: "10.25.0.0/24", gateway: nil,
                            subnet6: subnet6, projectId: project.id!))
                } afterResponse: { res in
                    #expect(res.status == .badRequest, "subnet6 '\(subnet6)' should be rejected")
                }
            }
        }
    }

    @Test("POST /api/networks rejects an IPv6 subnet overlapping the reserved service space (400)")
    func createRejectsSubnet6OverlappingServiceSpace() async throws {
        try await withNetworkTestApp { app, _, project, token in
            // The whole documented /32, not just the /64 holding fd00:ec2::254:
            // it also covers the per-network resolvers at fd00:ec2:1::<index>.
            for subnet6 in ["fd00:ec2::/64", "fd00:ec2:1::/64", "fd00:ec2:ffff::/64", "FD00:0EC2:0:0::/64"] {
                try await app.test(.POST, "/api/networks") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        CreateNetworkRequest(
                            name: "metadata-clash-net", subnet: "10.31.0.0/24", gateway: nil,
                            subnet6: subnet6, projectId: project.id!))
                } afterResponse: { res in
                    #expect(res.status == .badRequest, "subnet6 '\(subnet6)' should be rejected")
                    // The JSON body escapes the CIDR's slashes, so match the prose.
                    #expect(res.body.string.contains("reserved for Strato's own link-local services"))
                }
            }

            // The neighbouring prefixes are ordinary tenant space.
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "metadata-neighbour-net", subnet: "10.32.0.0/24", gateway: nil,
                        subnet6: "fd00:ec3::/64", projectId: project.id!))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("A network can't take the ranges reserved for NAT64")
    func rejectsNAT64Ranges() async throws {
        try await withNetworkTestApp { app, _, project, token in
            let body = CreateNetworkRequest(name: "nat64", subnet6: "64:ff9b::/64", projectId: project.id!)
            let response = try await send(.POST, "", token: token, body: body, in: app)
            #expect(response.status == .badRequest, "\(response.body.string)")
        }
        for subnet6 in ["64:ff9b::/64", "64:ff9b:1::/64", "64:ff9b:1:ffff::/64"] {
            let request = UpdateNetworkRequest(subnet6: subnet6)
            #expect(throws: Abort.self) {
                try NetworkController.requestedIPv6Addressing(
                    request: request, currentSubnet6: nil, currentGateway6: nil)
            }
            // One that has it from before the rule stays editable.
            let kept = try NetworkController.requestedIPv6Addressing(
                request: request, currentSubnet6: subnet6, currentGateway6: nil)
            #expect(kept?.subnet6 == subnet6)
            #expect(throws: Never.self) {
                try NetworkController.validateAddressing6(subnet6: subnet6, gateway6: nil)
            }
        }
        #expect(throws: Never.self) { try NetworkController.assertNotReservedForNAT64("64:ff9b:2::/64") }
    }

    @Test("PUT /api/networks rejects an IPv6 subnet overlapping the reserved service space (400)")
    func updateRejectsSubnet6OverlappingServiceSpace() async throws {
        try await withNetworkTestApp { app, user, project, token in
            let network = LogicalNetwork(
                name: "metadata-update-net", subnet: "10.33.0.0/24", gateway: "10.33.0.1",
                projectID: project.id!, createdByID: user.id!)
            try await network.save(on: app.db)

            try await app.test(.PUT, "/api/networks/\(network.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(subnet6: "fd00:ec2::/64"))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("reserved for Strato's own link-local services"))
            }

            let reloaded = try await LogicalNetwork.find(network.id!, on: app.db)
            #expect(reloaded?.subnet6 == nil)
        }
    }

    @Test("Startup audit finds networks that predate the service-space reservation")
    func startupAuditFindsExistingServiceSpaceCollision() async throws {
        try await withNetworkTestApp { app, user, project, _ in
            let colliding = LogicalNetwork(
                name: "legacy-service-space-net", subnet: "10.34.0.0/24", gateway: "10.34.0.1",
                subnet6: "fd00:ec2:abcd::/64", gateway6: "fd00:ec2:abcd::1",
                projectID: project.id!, createdByID: user.id!)
            try await colliding.save(on: app.db)

            let found = try await NetworkServiceSpaceAudit.collidingNetworks(on: app.db)
            #expect(found.map(\.id).contains(colliding.id))
        }
    }

    @Test("PUT /api/networks adds IPv6 to an in-use v4-only network, bumping the generation")
    func updateAddsIPv6ToInUseNetwork() async throws {
        try await withNetworkTestApp { app, user, project, token in
            let network = LogicalNetwork(
                name: "grow6-net", subnet: "10.28.0.0/24", gateway: "10.28.0.1",
                projectID: project.id!, createdByID: user.id!)
            try await network.save(on: app.db)
            // In use by a NIC — additive IPv6 must still be allowed.
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "grow6-vm", project: project)
            let nic = VMNetworkInterface(
                vmID: vm.id!, logicalNetworkID: network.id!, macAddress: MACAllocator.generateCandidate().description)
            try await nic.save(on: app.db)

            try await app.test(.PUT, "/api/networks/\(network.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(ipv6Enabled: true))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let updated = try res.content.decode(NetworkResponse.self)
                #expect(updated.subnet6?.hasPrefix("fd") == true)
                #expect(updated.gateway6 != nil)
            }

            let persisted = try await LogicalNetwork.find(network.id, on: app.db)
            #expect(persisted?.generation == 2)
        }
    }

    @Test("An IPv6 enable no-op uses the pair reloaded under the row lock")
    func ipv6NoOpUsesLockedPair() throws {
        let request = UpdateNetworkRequest(ipv6Enabled: true)

        // The request began while the first pair was current. Another update
        // committed the second pair before this request acquired the row lock.
        // Re-deriving from the locked values must not restore the stale pair.
        let result = try NetworkController.requestedIPv6Addressing(
            request: request, currentSubnet6: "fd00:42::/64",
            currentGateway6: "fd00:42::fe")
        let requested = try #require(result)
        #expect(requested.subnet6 == "fd00:42::/64")
        #expect(requested.gateway6 == "fd00:42::fe")
    }

    @Test("PUT /api/networks rejects removing IPv6 while v6 addresses are allocated (409)")
    func updateRejectsRemovingIPv6InUse() async throws {
        try await withNetworkTestApp { app, user, project, token in
            let network = LogicalNetwork(
                name: "shrink6-net", subnet: "10.29.0.0/24", gateway: "10.29.0.1",
                subnet6: "fd00:29::/64", gateway6: "fd00:29::1",
                projectID: project.id!, createdByID: user.id!)
            try await network.save(on: app.db)
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "shrink6-vm", project: project)
            let nic = VMNetworkInterface(
                vmID: vm.id!, logicalNetworkID: network.id!, macAddress: MACAllocator.generateCandidate().description)
            try await nic.save(on: app.db)
            let address6 = VMInterfaceAddress(
                interfaceID: nic.id!, logicalNetworkID: network.id!, family: .ipv6,
                address: "fd00:29::100", prefixLength: 64, gateway: "fd00:29::1")
            try await address6.save(on: app.db)

            try await app.test(.PUT, "/api/networks/\(network.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(ipv6Enabled: false))
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            // Changing the established subnet6 is equally rejected.
            try await app.test(.PUT, "/api/networks/\(network.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(subnet6: "fd00:99::/64"))
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("POST /api/networks rejects an invalid subnet, and a gateway outside the subnet (400)")
    func createRejectsInvalidSubnet() async throws {
        try await withNetworkTestApp { app, _, project, token in
            for (subnet, gateway, reason) in [
                ("10.0.0.0/31", nil, "Invalid subnet"),
                ("10.30.0.0/24", "10.31.0.1", "is not a host address inside subnet"),
            ] as [(String, String?, String)] {
                let response = try await send(
                    .POST, "", token: token,
                    body: CreateNetworkRequest(
                        name: "bad-net", subnet: subnet, gateway: gateway, projectId: project.id!),
                    in: app)
                #expect(response.status == .badRequest, "\(subnet)")
                #expect(try response.content.decode(ErrorBody.self).reason.contains(reason))
            }
        }
    }

    @Test("POST /api/networks accepts a name another project already uses")
    func createAllowsDuplicateNameAcrossProjects() async throws {
        try await withNetworkTestApp { app, user, project, token in
            // The acceptance criterion of issue #765: two projects can each own
            // a network called "default", on the same subnet, without sharing
            // an L2 domain or an IP pool.
            let builder = TestDataBuilder(db: app.db)
            let otherProject = try await builder.createProject(
                name: "Neighbour Project", description: "p",
                organization: try await Organization.find(user.currentOrganizationId, on: app.db))
            let theirs = try await builder.createNetwork(
                name: "default", project: otherProject, subnet: "10.41.0.0/24", gateway: "10.41.0.1")

            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "default", subnet: "10.41.0.0/24", gateway: nil,
                        projectId: project.id!))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let mine = try res.content.decode(NetworkResponse.self)
                #expect(mine.name == theirs.name)
                #expect(mine.subnet == theirs.subnet)
                #expect(mine.id != theirs.id)
                #expect(mine.projectId == project.id)
            }
        }
    }

    @Test("POST /api/networks denied without create_network permission (403)")
    func createDeniedWithoutPermission() async throws {
        try await withNetworkTestApp { app, _, project, _ in
            // A project viewer can see the project but holds no
            // network:create.
            let viewer = try await TestDataBuilder(db: app.db).createUser(
                username: "net-viewer", email: "net-viewer@example.com")
            try await RoleBindingService.grant(
                principalType: .user, principalID: viewer.id!, role: .viewer,
                nodeType: .project, nodeID: project.id!, createdBy: nil, on: app.db)
            let viewerToken = try await viewer.generateAPIKey(on: app.db)

            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: viewerToken)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "denied-net", subnet: "10.50.0.0/24", gateway: nil, projectId: project.id!))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    // MARK: - Update

    @Test("A subnet is stored without host bits, and repeating it in either form is no change")
    func subnetIsCanonical() async throws {
        try await withNetworkTestApp { app, _, project, token in
            var created: NetworkResponse?
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "host-bits", subnet: "10.63.0.5/24", gateway: nil, projectId: project.id!))
            } afterResponse: { res in
                #expect(res.status == .ok)
                created = try res.content.decode(NetworkResponse.self)
            }
            #expect(created?.subnet == "10.63.0.0/24")
            #expect(created?.gateway == "10.63.0.1")
            let networkID = try #require(created?.id)

            // In use, so a change of subnet would be refused.
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "on-network", project: project)
            try await VMNetworkInterface(
                vmID: vm.requireID(), logicalNetworkID: networkID, macAddress: "02:00:00:00:63:01",
                deviceName: "net0", orderIndex: 0
            ).save(on: app.db)
            // A row from before subnets were stored in this form.
            let network = try #require(try await LogicalNetwork.find(networkID, on: app.db))
            network.subnet = "10.63.0.5/24"
            try await network.save(on: app.db)
            for (subnet, status) in [
                ("10.63.0.5/24", HTTPStatus.ok), ("10.63.0.0/24", .ok), ("10.63.0.0/25", .conflict),
            ] {
                try await app.test(.PUT, "/api/networks/\(networkID)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(UpdateNetworkRequest(subnet: subnet))
                } afterResponse: { res in
                    #expect(res.status == status, "\(subnet)")
                }
            }
            #expect(try await LogicalNetwork.find(networkID, on: app.db)?.subnet == "10.63.0.0/24")
        }
    }

    @Test("PUT /api/networks toggling external access bumps the realization generation")
    func updateExternalAccessBumpsGeneration() async throws {
        try await withNetworkTestApp { app, user, project, token in
            let network = LogicalNetwork(
                name: "l3-net", subnet: "10.61.0.0/24", gateway: "10.61.0.1",
                projectID: project.id!, createdByID: user.id!)
            try await network.save(on: app.db)
            let startGeneration = network.generation

            // Toggling external access is L3-affecting → generation bumps.
            try await app.test(.PUT, "/api/networks/\(network.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(externalAccess: false))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let updated = try res.content.decode(NetworkResponse.self)
                #expect(updated.externalAccess == false)
            }
            let afterToggle = try await LogicalNetwork.find(network.id, on: app.db)
            #expect(afterToggle?.generation == startGeneration + 1)

            // DHCP is part of the observed fabric, so its edit also gets a
            // generation that callers can wait for.
            try await app.test(.PUT, "/api/networks/\(network.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(dhcpEnabled: false))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            let afterDHCP = try await LogicalNetwork.find(network.id, on: app.db)
            #expect(afterDHCP?.generation == startGeneration + 2)
            #expect(afterDHCP?.convergenceDeadline != nil)
        }
    }

    @Test("Concurrent L3 updates merge and receive consecutive generations")
    func concurrentL3UpdatesReceiveConsecutiveGenerations() async throws {
        try await withNetworkTestApp { app, user, project, token in
            let network = LogicalNetwork(
                name: "concurrent-l3-net", subnet: "10.62.0.0/24", gateway: "10.62.0.1",
                projectID: project.id!, createdByID: user.id!)
            try await network.save(on: app.db)
            let networkID = try network.requireID()
            let startGeneration = network.generation

            async let gatewayUpdate: Void = {
                try await app.test(.PUT, "/api/networks/\(networkID)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(UpdateNetworkRequest(gateway: "10.62.0.254"))
                } afterResponse: { res in
                    #expect(res.status == .ok)
                }
            }()
            async let externalAccessUpdate: Void = {
                try await app.test(.PUT, "/api/networks/\(networkID)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(UpdateNetworkRequest(externalAccess: false))
                } afterResponse: { res in
                    #expect(res.status == .ok)
                }
            }()
            _ = try await (gatewayUpdate, externalAccessUpdate)

            let persisted = try #require(try await LogicalNetwork.find(networkID, on: app.db))
            #expect(persisted.gateway == "10.62.0.254")
            #expect(persisted.externalAccess == false)
            #expect(persisted.generation == startGeneration + 2)
        }
    }

    @Test("The metadata service defaults on and toggles with an observed generation")
    func metadataEnabledDefaultsOnAndBumpsGeneration() async throws {
        try await withNetworkTestApp { app, user, project, token in
            // Created through the API, not the model, so this covers the
            // controller's default rather than the model's.
            var created: NetworkResponse?
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "md-net", subnet: "10.62.0.0/24", projectId: project.id!))
            } afterResponse: { res in
                #expect(res.status == .ok)
                created = try res.content.decode(NetworkResponse.self)
                // An opt-out: the metadata service replaces the seed ISO, so a
                // network that never mentions it still publishes it.
                #expect(created?.metadataEnabled == true)
            }
            let networkID = try #require(created?.id)
            let startGeneration = try #require(
                await LogicalNetwork.find(networkID, on: app.db)?.generation)

            try await app.test(.PUT, "/api/networks/\(networkID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(metadataEnabled: false))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let disabled = try res.content.decode(NetworkResponse.self)
                #expect(disabled.metadataEnabled == false)
            }

            let updated = try await LogicalNetwork.find(networkID, on: app.db)
            #expect(updated?.metadataEnabled == false)
            #expect(updated?.generation == startGeneration + 1)
            #expect(updated?.convergenceDeadline != nil)

            // And back on, since turning it off is the half that has to delete
            // a live port.
            try await app.test(.PUT, "/api/networks/\(networkID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(metadataEnabled: true))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            let reEnabled = try await LogicalNetwork.find(networkID, on: app.db)
            #expect(reEnabled?.metadataEnabled == true)
            #expect(reEnabled?.generation == startGeneration + 2)
        }
    }

    @Test("The resolver defaults on, toggles with an observed generation, and stays when an edit omits it")
    func resolverEnabledDefaultsOnAndBumpsGeneration() async throws {
        try await withNetworkTestApp { app, user, project, token in
            var created: NetworkResponse?
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "res-net", subnet: "10.66.0.0/24", projectId: project.id!))
            } afterResponse: { res in
                #expect(res.status == .ok)
                created = try res.content.decode(NetworkResponse.self)
                // An opt-*out*, like the metadata service. It forwards through
                // the hypervisor's own egress (ADR 0008), so a network that had
                // working resolvers keeps them and one that could not reach a
                // public resolver at all starts being able to.
                #expect(created?.resolverEnabled == true)
                // Allocated on the create that turned it on, not lazily: an
                // address the control plane has not committed to is one no agent
                // may realize, so the sync would carry nil until something else
                // wrote the row.
                #expect(created?.resolverAddresses?.count == 2)
            }
            let networkID = try #require(created?.id)
            let startGeneration = try #require(
                await LogicalNetwork.find(networkID, on: app.db)?.generation)
            let allocated = try #require(
                await LogicalNetwork.find(networkID, on: app.db)?.resolverIndex)

            try await app.test(.PUT, "/api/networks/\(networkID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(resolverEnabled: false))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let disabled = try res.content.decode(NetworkResponse.self)
                #expect(disabled.resolverEnabled == false)
                // Still reported: the response says what the network *holds*,
                // and the index is kept across a disable so re-enabling cannot
                // move a live address. What goes off the wire to agents is
                // `resolverAddressesIfEnabled`, which is a different question.
                #expect(disabled.resolverAddresses?.count == 2)
            }

            let updated = try await LogicalNetwork.find(networkID, on: app.db)
            #expect(updated?.resolverEnabled == false)
            #expect(updated?.generation == startGeneration + 1)
            #expect(updated?.convergenceDeadline != nil)

            try await app.test(.PUT, "/api/networks/\(networkID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(resolverEnabled: true))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            let reEnabled = try await LogicalNetwork.find(networkID, on: app.db)
            #expect(reEnabled?.resolverEnabled == true)
            #expect(reEnabled?.generation == startGeneration + 2)
            // **The same index, not a fresh one.** Moving it would change what
            // guests were told over DHCP and strand every lease until it
            // renewed, so re-enabling reuses what the network already holds.
            #expect(reEnabled?.resolverIndex == allocated)

            // Every dialog resubmits the whole form, so an older client that
            // does not know the field must not turn the resolver off by
            // leaving it out.
            try await app.test(.PUT, "/api/networks/\(networkID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(dnsServers: ["9.9.9.9"]))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            let edited = try await LogicalNetwork.find(networkID, on: app.db)
            #expect(edited?.resolverEnabled == true)
            #expect(edited?.dnsServers == ["9.9.9.9"])
        }
    }

    @Test("Every network gets a resolver address of its own")
    func resolverAddressesAreDistinctAcrossNetworks() async throws {
        // The property the host-namespace design rests on (ADR 0008): the
        // addresses are terminated in one shared namespace on any host running
        // NICs on both networks, so two networks sharing a pair is not a
        // cosmetic clash but two resolvers fighting over one bind address.
        try await withNetworkTestApp { app, user, project, token in
            var addresses: [[String]] = []
            var indexes: [Int] = []
            for (offset, name) in ["res-a", "res-b", "res-c"].enumerated() {
                try await app.test(.POST, "/api/networks") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        CreateNetworkRequest(
                            name: name, subnet: "10.7\(offset).0.0/24", projectId: project.id!))
                } afterResponse: { res in
                    #expect(res.status == .ok)
                    let created = try res.content.decode(NetworkResponse.self)
                    addresses.append(try #require(created.resolverAddresses))
                    let row = try await LogicalNetwork.find(created.id, on: app.db)
                    indexes.append(try #require(row?.resolverIndex))
                }
            }
            #expect(Set(addresses.flatMap { $0 }).count == 6)
            #expect(Set(indexes).count == 3)
            // IPv4 first, then the v6 ULA — the order the agent reads them in.
            for (pair, index) in zip(addresses, indexes) {
                #expect(
                    pair == [
                        NetworkResolverEndpoint.address(forIndex: index),
                        NetworkResolverEndpoint.addressV6(forIndex: index),
                    ])
                #expect(pair[0].hasPrefix("169.254."))
                #expect(pair[1].hasPrefix("fd00:ec2:1::"))
            }
        }
    }

    @Test("A network that never had a resolver carries no address")
    func disabledAtCreateAllocatesNothing() async throws {
        // Allocation happens on the write that turns the flag on, so a network
        // created with it off consumes nothing from a fleet-wide space.
        try await withNetworkTestApp { app, user, project, token in
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateNetworkRequest(
                        name: "res-none", subnet: "10.68.0.0/24", projectId: project.id!,
                        resolverEnabled: false))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let created = try res.content.decode(NetworkResponse.self)
                #expect(created.resolverEnabled == false)
                #expect(created.resolverAddresses == nil)
                let row = try await LogicalNetwork.find(created.id, on: app.db)
                #expect(row?.resolverIndex == nil)
            }
        }
    }

    @Test("The zone-resolution warning names whichever thing is withholding the resolver")
    func zoneResolutionWarningBranches() throws {
        let network = LogicalNetwork(
            name: "warn", subnet: "10.90.0.0/24", projectID: UUID(), resolverIndex: 400)

        // Nothing attached: nothing to fail to deliver, whatever the resolver
        // is doing.
        network.resolverEnabled = false
        #expect(
            ResolverCapability.zoneResolutionWarning(
                network: network, attachedZoneCount: 0, incapableAgentNames: ["old-host"]) == nil)

        let off = try #require(
            ResolverCapability.zoneResolutionWarning(
                network: network, attachedZoneCount: 1, incapableAgentNames: []))
        #expect(off.contains("resolver is off"))
        #expect(off.contains("its attached DNS zone"))

        network.resolverEnabled = true
        #expect(
            ResolverCapability.zoneResolutionWarning(
                network: network, attachedZoneCount: 2, incapableAgentNames: []) == nil)

        let incapable = try #require(
            ResolverCapability.zoneResolutionWarning(
                network: network, attachedZoneCount: 2, incapableAgentNames: ["hv-1", "hv-2"]))
        #expect(incapable.contains("hv-1, hv-2"))
        // Plural, because the count is the operator's own attachment count.
        #expect(incapable.contains("its 2 attached DNS zones"))

        // The pre-STR-40 state the backfill exists to remove.
        network.resolverIndex = nil
        let unallocated = try #require(
            ResolverCapability.zoneResolutionWarning(
                network: network, attachedZoneCount: 1, incapableAgentNames: []))
        #expect(unallocated.contains("no address allocated"))
    }

    /// `IPAddressingTests` covers the comparison within a family.
    @Test("Subnets of different families never overlap, and one that can't be parsed always does")
    func subnetOverlapAcrossFamilies() {
        #expect(NetworkController.subnetsOverlap("10.0.0.0/16", "10.0.1.0/24"))
        #expect(NetworkController.subnetsOverlap("fd00:1::/64", "fd00:1::/64"))
        #expect(!NetworkController.subnetsOverlap("10.0.0.0/24", "10.0.1.0/24"))
        #expect(!NetworkController.subnetsOverlap("10.0.0.0/8", "::/0"))
        #expect(NetworkController.subnetsOverlap("10.0.0.0/24", "nonsense"))
        #expect(NetworkController.subnetsOverlap("nonsense", "fd00:1::/64"))
    }

    @Test("POST /api/networks rejects a name or a range that another network of the project has (409)")
    func createRejectsClashWithSibling() async throws {
        try await withNetworkTestApp { app, user, project, token in
            let existing = LogicalNetwork(
                name: "taken", subnet: "10.50.0.0/16", gateway: "10.50.0.1",
                subnet6: "fd00:aa:bb:cc::/64", gateway6: "fd00:aa:bb:cc::1",
                projectID: project.id!, createdByID: user.id!)
            try await existing.save(on: app.db)

            for (name, subnet, subnet6, reason) in [
                ("taken", "10.60.0.0/24", nil, "A network named 'taken' already exists"),
                ("inside", "10.50.1.0/24", nil, "Subnet 10.50.1.0/24 overlaps network 'taken'"),
                (
                    "same-ipv6", "10.61.0.0/24", "fd00:00aa:bb:cc::/64",
                    "IPv6 subnet fd00:aa:bb:cc::/64 overlaps network 'taken'"
                ),
            ] as [(String, String, String?, String)] {
                let response = try await send(
                    .POST, "", token: token,
                    body: CreateNetworkRequest(
                        name: name, subnet: subnet, subnet6: subnet6, projectId: project.id!),
                    in: app)
                #expect(response.status == .conflict, "\(name)")
                #expect(try response.content.decode(ErrorBody.self).reason.contains(reason))
            }
        }
    }

    @Test("PUT /api/networks renames a network that is in use, but doesn't change its gateway (409)")
    func updateWhileInUse() async throws {
        try await withNetworkTestApp { app, user, project, token in
            let network = LogicalNetwork(
                name: "used-net", subnet: "10.70.0.0/24", gateway: "10.70.0.1",
                projectID: project.id!, createdByID: user.id!)
            try await network.save(on: app.db)

            let vm = try await TestDataBuilder(db: app.db).createVM(name: "nic-vm", project: project)
            let nic = VMNetworkInterface(
                vmID: vm.id!, logicalNetworkID: network.id!, macAddress: MACAllocator.generateCandidate().description)
            try await nic.save(on: app.db)

            let refused = try await send(
                .PUT, "/\(network.id!)", token: token, body: UpdateNetworkRequest(gateway: "10.70.0.254"), in: app)
            #expect(refused.status == .conflict)

            // Safe since issue #765: the NIC references the row by id, so the
            // name is a label nothing resolves through.
            let response = try await send(
                .PUT, "/\(network.id!)", token: token, body: UpdateNetworkRequest(name: "renamed-net"), in: app)
            #expect(response.status == .ok)
            let renamed = try response.content.decode(NetworkResponse.self)
            #expect(renamed.name == "renamed-net")
            #expect(renamed.gateway == "10.70.0.1")

            let reloaded = try await VMNetworkInterface.find(nic.id, on: app.db)
            #expect(reloaded?.logicalNetworkID == network.id)
        }
    }

    // MARK: - Delete

    @Test("DELETE /api/networks refuses a network with a VM or sandbox interface, and removes an unused one")
    func deleteOnlyWhenUnused() async throws {
        try await withNetworkTestApp { app, _, project, token in
            let builder = TestDataBuilder(db: app.db)
            let network = try await builder.createNetwork(
                name: "busy-net", project: project, subnet: "10.90.0.0/24", gateway: "10.90.0.1")
            let networkID = try network.requireID()
            func delete() async throws -> HTTPStatus {
                try await send(.DELETE, "/\(networkID)", token: token, body: [String: String](), in: app).status
            }

            let vm = try await builder.createVM(name: "busy-vm", project: project)
            let vmNIC = VMNetworkInterface(
                vmID: try vm.requireID(), logicalNetworkID: networkID,
                macAddress: MACAllocator.generateCandidate().description)
            try await vmNIC.save(on: app.db)
            #expect(try await delete() == .conflict)
            try await vmNIC.delete(on: app.db)

            // A sandbox NIC holds an address from the same pool, so the network
            // is in use — the guard used to count VM interfaces only.
            let sandbox = try await builder.createSandbox(name: "sb", project: project)
            let sandboxNIC = SandboxNetworkInterface(
                sandboxID: try sandbox.requireID(), logicalNetworkID: networkID,
                macAddress: MACAllocator.generateCandidate().description)
            try await sandboxNIC.save(on: app.db)
            #expect(try await delete() == .conflict)
            #expect(try await LogicalNetwork.find(networkID, on: app.db) != nil)
            try await sandboxNIC.delete(on: app.db)

            #expect(try await delete() == .noContent)
            #expect(try await LogicalNetwork.find(networkID, on: app.db) == nil)
        }
    }

    // MARK: - Search domain
    //
    // `domainName` is not carried as text anywhere it lands: the agent
    // interpolates it into the guest's netplan `network-config` and into OVN's
    // DHCP option map (issue #876). Held to the DNS zone grammar on write, so a
    // value that would restructure either document never reaches the row.

    @Test("POST /api/networks stores a search domain in the zone-name spelling, and a blank one as absent")
    func createNormalizesDomainName() async throws {
        try await withNetworkTestApp { app, _, project, token in
            // Unlike a zone name, which is a name to serve, one label is enough:
            // `internal` is a legitimate thing to append to an unqualified
            // lookup. The structural safety comes from the label grammar, not
            // from the label count.
            let cases: [(typed: String, stored: String?)] = [
                ("  Corp.Example.COM.  ", "corp.example.com"), ("internal", "internal"), ("   ", nil),
            ]
            for (index, domain) in cases.enumerated() {
                let response = try await send(
                    .POST, "", token: token,
                    body: CreateNetworkRequest(
                        name: "domain-net-\(index)", subnet: "10.92.\(index).0/24", projectId: project.id!,
                        domainName: domain.typed),
                    in: app)
                #expect(response.status == .ok, "'\(domain.typed)'")
                #expect(try response.content.decode(NetworkResponse.self).domainName == domain.stored)
            }
        }
    }

    @Test("POST /api/networks rejects search domains that break the documents they land in (400)")
    func createRejectsMalformedDomainNames() async throws {
        try await withNetworkTestApp { app, _, project, token in
            // The interior newlines used to survive the trim and land at
            // netplan's key indentation, giving every static NIC on the network
            // an attacker-chosen default route.
            let smuggled = """
                corp.example.com
                    routes:
                      - to: 0.0.0.0/0
                        via: 10.0.0.99
                """
            // `]`/`,`/`#` make netplan's flow sequence unparseable — cloud-init
            // then discards the whole network-config and the VM boots with no
            // addressing; `"` ends OVN's quoted option early, failing DHCP.
            let rejected = [smuggled, "corp.example.com]", "a,b.example.com", "corp.example.com # x", "corp\".com"]
            for (index, domain) in rejected.enumerated() {
                try await app.test(.POST, "/api/networks") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        CreateNetworkRequest(
                            name: "bad-domain-\(index)", subnet: "10.94.\(index).0/24", projectId: project.id!,
                            domainName: domain))
                } afterResponse: { res in
                    #expect(res.status == .badRequest, "'\(domain)' should be rejected")
                }
            }
            #expect(try await LogicalNetwork.query(on: app.db).count() == 0)
        }
    }

    @Test("PUT /api/networks validates the search domain, leaving the stored one intact on refusal")
    func updateValidatesDomainName() async throws {
        try await withNetworkTestApp { app, user, project, token in
            let network = LogicalNetwork(
                name: "domain-edit-net", subnet: "10.96.0.0/24", gateway: "10.96.0.1",
                projectID: project.id!, createdByID: user.id!, domainName: "corp.example.com")
            try await network.save(on: app.db)

            try await app.test(.PUT, "/api/networks/\(network.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(domainName: "corp.example.com\n    routes: []"))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }

            let unchanged = try await LogicalNetwork.find(network.id, on: app.db)
            #expect(unchanged?.domainName == "corp.example.com")

            // An empty string still clears it — the one non-domain value the
            // field accepts.
            try await app.test(.PUT, "/api/networks/\(network.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateNetworkRequest(domainName: ""))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let cleared = try res.content.decode(NetworkResponse.self)
                #expect(cleared.domainName == nil)
            }
        }
    }

    @Test("The index scan is sequential and skips what it must not hand out")
    func resolverIndexScan() {
        // Pure, so it can assert the range's edges without 65k round trips.
        #expect(ResolverAddressAllocator.firstFree(after: []) == NetworkResolverEndpoint.firstIndex)
        #expect(
            ResolverAddressAllocator.firstFree(after: [256, 257, 259]) == 258,
            "lowest free, not next-after-highest — a disabled network's index is reusable")

        // 169.254.169.254 is the metadata service's and falls inside the range;
        // handing it out would point a network's guests at a namespace serving
        // HTTP. 169.254.169.253 was the pre-STR-40 resolver constant.
        let metadata = (169 << 8) | 254
        let legacy = (169 << 8) | 253
        // The two are adjacent, so a scan that reaches them skips both and lands
        // past the metadata address.
        let used = Set(NetworkResolverEndpoint.firstIndex..<legacy)
        #expect(ResolverAddressAllocator.firstFree(after: used) == metadata + 1)

        // Exhaustion is a real outcome, not an infinite scan.
        let all = Set(NetworkResolverEndpoint.firstIndex...NetworkResolverEndpoint.lastIndex)
        #expect(ResolverAddressAllocator.firstFree(after: all) == nil)
    }
}

/// Most tests in this suite predate site placement and exercise unrelated
/// network behavior. Their requests and rows all use the real site created by
/// `withNetworkTestApp`; site-specific cases continue to pass an explicit ID.
private extension CreateNetworkRequest {
    init(
        name: String,
        subnet: String? = nil,
        gateway: String? = nil,
        subnet6: String? = nil,
        gateway6: String? = nil,
        ipv6Enabled: Bool? = nil,
        projectId: UUID? = nil,
        dhcpEnabled: Bool? = nil,
        dnsServers: [String]? = nil,
        domainName: String? = nil,
        leaseTime: Int? = nil,
        externalAccess: Bool? = nil,
        metadataEnabled: Bool? = nil,
        resolverEnabled: Bool? = nil
    ) {
        self.init(
            name: name,
            subnet: subnet,
            gateway: gateway,
            subnet6: subnet6,
            gateway6: gateway6,
            ipv6Enabled: ipv6Enabled,
            projectId: projectId,
            dhcpEnabled: dhcpEnabled,
            dnsServers: dnsServers,
            domainName: domainName,
            leaseTime: leaseTime,
            externalAccess: externalAccess,
            metadataEnabled: metadataEnabled,
            resolverEnabled: resolverEnabled,
            siteId: NetworkControllerTests.fixtureSiteID)
    }
}

private extension LogicalNetwork {
    convenience init(
        id: UUID? = nil,
        name: String,
        subnet: String,
        gateway: String? = nil,
        subnet6: String? = nil,
        gateway6: String? = nil,
        projectID: UUID,
        createdByID: UUID? = nil,
        dhcpEnabled: Bool = true,
        dnsServers: [String] = [],
        domainName: String? = nil,
        leaseTime: Int? = nil,
        externalAccess: Bool = true,
        metadataEnabled: Bool = true,
        resolverEnabled: Bool = true,
        resolverIndex: Int? = nil,
        generation: Int64 = 1
    ) {
        self.init(
            id: id,
            name: name,
            subnet: subnet,
            gateway: gateway,
            subnet6: subnet6,
            gateway6: gateway6,
            projectID: projectID,
            createdByID: createdByID,
            dhcpEnabled: dhcpEnabled,
            dnsServers: dnsServers,
            domainName: domainName,
            leaseTime: leaseTime,
            externalAccess: externalAccess,
            metadataEnabled: metadataEnabled,
            resolverEnabled: resolverEnabled,
            resolverIndex: resolverIndex,
            generation: generation,
            siteID: NetworkControllerTests.fixtureSiteID)
    }
}
