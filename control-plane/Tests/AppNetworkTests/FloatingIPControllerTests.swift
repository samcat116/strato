import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Tests for the floating IP API (issue #344): pool CRUD with CIDR
/// validation, lowest-free allocation, and the attach/detach lifecycle with
/// its guards (egress network required, project match, one per NIC, detach
/// before release).
@Suite("Floating IP Controller Tests", .serialized, .postgresFixture)
final class FloatingIPControllerTests {

    fileprivate static let fixtureSiteID = UUID(uuidString: "00000000-0000-4000-8000-000000000344")!

    private func withFloatingIPTestApp(
        _ test: (Application, User, Organization, Project, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "fipuser",
                email: "fip@example.com",
                displayName: "Floating IP User",
                isSystemAdmin: true
            )
            let org = try await builder.createOrganization(name: "FIP Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)

            let project = try await builder.createProject(
                name: "FIP Project",
                description: "Project for floating IP tests",
                organization: org
            )
            let site = Site(
                id: Self.fixtureSiteID,
                name: "Floating IP Test Site",
                organizationScope: .organization(try org.requireID()))
            try await site.save(on: app.db)
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, user, org, project, token)

        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    /// A pool over 203.0.113.0/29 with .1 as its gateway.
    private func createPool(
        app: Application, org: Organization, token: String, siteId: UUID? = nil
    ) async throws -> FloatingIPPoolResponse {
        let siteId = siteId ?? Self.fixtureSiteID
        var created: FloatingIPPoolResponse?
        try await app.test(.POST, "/api/floating-ip-pools") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            try req.content.encode([
                "name": "edge", "cidr": "203.0.113.0/29", "gateway": "203.0.113.1",
                "siteId": siteId.uuidString,
                "organizationId": org.id!.uuidString,
            ])
        } afterResponse: { res in
            #expect(res.status == .ok)
            created = try res.content.decode(FloatingIPPoolResponse.self)
        }
        return created!
    }

    /// A project VM with one NIC on `network` carrying a fixed IPv4 address,
    /// placed on a fresh agent (attach refuses unplaced VMs).
    private func createVMWithNIC(
        app: Application, org: Organization, project: Project, network: LogicalNetwork, fixedIP: String
    ) async throws -> (VM, VMNetworkInterface) {
        let builder = TestDataBuilder(db: app.db)
        let vm = try await builder.createVM(name: "fip-vm-\(UUID().uuidString.prefix(8))", project: project)
        let nic = VMNetworkInterface(
            vmID: vm.id!, logicalNetworkID: try network.requireID(),
            macAddress: MACAllocator.generateCandidate().description
        )
        try await nic.save(on: app.db)
        try await VMInterfaceAddress(
            interfaceID: nic.id!, logicalNetworkID: try network.requireID(), family: .ipv4,
            address: fixedIP, prefixLength: 24, gateway: network.gateway
        ).save(on: app.db)
        try await placeVM(vm, app: app, org: org)
        return (vm, nic)
    }

    @Test("POST /api/floating-ip-pools validates the CIDR and gateway")
    func poolValidation() async throws {
        try await withFloatingIPTestApp { app, _, org, _, token in
            for body in [
                [
                    "name": "bad", "cidr": "not-a-cidr",
                    "siteId": Self.fixtureSiteID.uuidString,
                    "organizationId": org.id!.uuidString,
                ],
                [
                    "name": "bad", "cidr": "203.0.113.0/31",
                    "siteId": Self.fixtureSiteID.uuidString,
                    "organizationId": org.id!.uuidString,
                ],
                [
                    "name": "bad", "cidr": "203.0.113.0/29", "gateway": "198.51.100.1",
                    "siteId": Self.fixtureSiteID.uuidString,
                    "organizationId": org.id!.uuidString,
                ],
            ] {
                try await app.test(.POST, "/api/floating-ip-pools") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(body)
                } afterResponse: { res in
                    #expect(res.status == .badRequest)
                }
            }

            let pool = try await self.createPool(app: app, org: org, token: token)
            #expect(pool.cidr == "203.0.113.0/29")
            #expect(pool.gateway == "203.0.113.1")
            #expect(pool.allocatedCount == 0)
        }
    }

    @Test("Overlapping pool CIDRs are rejected within a scope but allowed across sites")
    func poolOverlapGuard() async throws {
        try await withFloatingIPTestApp { app, _, org, _, token in
            _ = try await self.createPool(app: app, org: org, token: token)

            // An overlapping pool in the same site is rejected.
            try await app.test(.POST, "/api/floating-ip-pools") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "edge-overlap", "cidr": "203.0.113.0/28",
                    "siteId": Self.fixtureSiteID.uuidString,
                    "organizationId": org.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            // The same CIDR pinned to two *different* sites is two fabrics and
            // is allowed.
            let siteA = Site(name: "site-a", organizationScope: .organization(org.id!))
            let siteB = Site(name: "site-b", organizationScope: .organization(org.id!))
            try await siteA.save(on: app.db)
            try await siteB.save(on: app.db)
            for (name, site) in [("edge-a", siteA), ("edge-b", siteB)] {
                try await app.test(.POST, "/api/floating-ip-pools") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode([
                        "name": name, "cidr": "198.51.100.0/29",
                        "siteId": site.id!.uuidString,
                        "organizationId": org.id!.uuidString,
                    ])
                } afterResponse: { res in
                    #expect(res.status == .ok)
                }
            }
        }
    }

    @Test("Pool names are unique per owner, not per deployment")
    func poolNameScopedToOwner() async throws {
        try await withFloatingIPTestApp { app, _, org, _, token in
            let builder = TestDataBuilder(db: app.db)
            let otherOrg = try await builder.createOrganization(name: "FIP Other Org")
            let otherSite = Site(
                name: "FIP Other Site", organizationScope: .organization(try otherOrg.requireID()))
            try await otherSite.save(on: app.db)
            let ou = OrganizationalUnit(
                name: "FIP OU", description: "folder-owned pools", organizationID: org.id!,
                path: "/\(org.id!.uuidString)", depth: 1)
            try await ou.save(on: app.db)

            func createPublicPool(
                cidr: String, siteID: UUID, owner: [String: String]
            ) async throws -> HTTPStatus {
                var status: HTTPStatus = .internalServerError
                try await app.test(.POST, "/api/floating-ip-pools") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        ["name": "public", "cidr": cidr, "siteId": siteID.uuidString]
                            .merging(owner) { a, _ in a })
                } afterResponse: { res in
                    status = res.status
                }
                return status
            }

            let first = try await createPublicPool(
                cidr: "203.0.113.0/29", siteID: Self.fixtureSiteID,
                owner: ["organizationId": org.id!.uuidString])
            #expect(first == .ok)

            // A second organization takes the same name: the whole point.
            let secondOrg = try await createPublicPool(
                cidr: "198.51.100.0/29", siteID: try otherSite.requireID(),
                owner: ["organizationId": otherOrg.id!.uuidString])
            #expect(secondOrg == .ok)

            // So does a folder inside the first organization — the two owner
            // columns are indexed separately.
            let folderOwned = try await createPublicPool(
                cidr: "192.0.2.0/29", siteID: Self.fixtureSiteID,
                owner: ["organizationalUnitId": ou.id!.uuidString])
            #expect(folderOwned == .ok)

            // Within one owner the name is still taken.
            let duplicate = try await createPublicPool(
                cidr: "203.0.113.8/29", siteID: Self.fixtureSiteID,
                owner: ["organizationId": org.id!.uuidString])
            #expect(duplicate == .conflict)
        }
    }

    @Test("A gateway update matching an allocated address is rejected")
    func gatewayCollisionGuard() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                // Lowest free past the .1 gateway.
                let address = try res.content.decode(FloatingIPResponse.self).address
                #expect(address == "203.0.113.2")
            }

            // Re-pointing the gateway onto the live allocation → 409.
            try await app.test(.PUT, "/api/floating-ip-pools/\(pool.id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "gateway": "203.0.113.2", "siteId": Self.fixtureSiteID.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            // A free address is fine.
            try await app.test(.PUT, "/api/floating-ip-pools/\(pool.id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "gateway": "203.0.113.3", "siteId": Self.fixtureSiteID.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .ok)
                let gateway = try res.content.decode(FloatingIPPoolResponse.self).gateway
                #expect(gateway == "203.0.113.3")
            }
        }
    }

    @Test("Attaching a second floating IP to a NIC fails on the schema backstop even without the pre-check")
    func nicAttachmentUniquenessBackstop() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            let network = LogicalNetwork(
                name: "backstop-net", subnet: "10.50.0.0/24", gateway: "10.50.0.1",
                projectID: try project.requireID(), externalAccess: true)
            try await network.save(on: app.db)
            let (_, nic) = try await self.createVMWithNIC(
                app: app, org: org, project: project, network: network, fixedIP: "10.50.0.5")

            // First attachment via direct row write (simulating a concurrent
            // winner the controller's pre-check didn't see).
            let first = FloatingIP(
                poolID: pool.id, address: "203.0.113.2", projectID: project.id!, interfaceID: nic.id!)
            try await first.save(on: app.db)

            // Second row targeting the same NIC hits the partial unique index.
            let second = FloatingIP(
                poolID: pool.id, address: "203.0.113.3", projectID: project.id!, interfaceID: nic.id!)
            await #expect(throws: (any Error).self) {
                try await second.save(on: app.db)
            }
        }
    }

    @Test("Allocation hands out the lowest free address, skips the gateway, and exhausts to 409")
    func allocationSequence() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)

            // /29 host range is .1–.6; .1 is the gateway, so five addresses.
            var allocated: [String] = []
            for _ in 0..<5 {
                try await app.test(.POST, "/api/floating-ips") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode([
                        "poolId": pool.id.uuidString, "projectId": project.id!.uuidString,
                    ])
                } afterResponse: { res in
                    #expect(res.status == .ok)
                    allocated.append(try res.content.decode(FloatingIPResponse.self).address)
                }
            }
            #expect(allocated == ["203.0.113.2", "203.0.113.3", "203.0.113.4", "203.0.113.5", "203.0.113.6"])

            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("A repeated Idempotency-Key reserves one address, and keeps answering after its release")
    func allocationReplay() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            let otherProject = Project(
                name: "Other", description: "", organizationID: try org.requireID(), path: "/other")
            try await otherProject.save(on: app.db)

            func allocate(projectID: UUID) async throws -> (HTTPStatus, FloatingIPResponse?) {
                var result: (HTTPStatus, FloatingIPResponse?) = (.internalServerError, nil)
                try await app.test(.POST, "/api/floating-ips") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    req.headers.replaceOrAdd(name: "Idempotency-Key", value: "reserve-once")
                    try req.content.encode(["poolId": pool.id.uuidString, "projectId": projectID.uuidString])
                } afterResponse: { res in
                    result = (res.status, try? res.content.decode(FloatingIPResponse.self))
                }
                return result
            }

            let first = try await allocate(projectID: project.requireID())
            let retry = try await allocate(projectID: project.requireID())
            #expect(first.0 == .ok)
            #expect(retry.0 == .ok)
            let id = try #require(first.1?.id)
            #expect(retry.1?.id == id)
            #expect(retry.1?.address == first.1?.address)
            #expect(try await FloatingIP.query(on: app.db).count() == 1)

            #expect(try await allocate(projectID: otherProject.requireID()).0 == .unprocessableEntity)
            #expect(try await FloatingIP.query(on: app.db).count() == 1)

            try await FloatingIP.query(on: app.db).delete()
            let afterRelease = try await allocate(projectID: project.requireID())
            #expect(afterRelease.0 == .ok)
            #expect(afterRelease.1?.id == id)
            #expect(try await FloatingIP.query(on: app.db).count() == 0)
        }
    }

    @Test("Attach requires an egress network, matches projects, and bumps the network generation")
    func attachLifecycle() async throws {
        try await withFloatingIPTestApp { app, user, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)

            let egress = LogicalNetwork(
                name: "egress-net", subnet: "10.40.0.0/24", gateway: "10.40.0.1",
                projectID: try project.requireID(), externalAccess: true)
            try await egress.save(on: app.db)
            let isolated = LogicalNetwork(
                name: "isolated-net", subnet: "10.41.0.0/24", gateway: "10.41.0.1",
                projectID: try project.requireID(), externalAccess: false)
            try await isolated.save(on: app.db)

            let (vm, nic) = try await self.createVMWithNIC(
                app: app, org: org, project: project, network: egress, fixedIP: "10.40.0.5")
            let (isolatedVM, _) = try await self.createVMWithNIC(
                app: app, org: org, project: project, network: isolated, fixedIP: "10.41.0.5")

            var fipId: UUID?
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                fipId = try res.content.decode(FloatingIPResponse.self).id
            }

            // No-egress network → 409.
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["vmId": isolatedVM.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            // Cross-project VM → 400, the one status every cross-project
            // refusal answers with (issue #777); was 409.
            let builder = TestDataBuilder(db: app.db)
            let otherProject = try await builder.createProject(
                name: "Other FIP Project", description: "", organization: org)
            let (foreignVM, _) = try await self.createVMWithNIC(
                app: app, org: org, project: otherProject, network: egress, fixedIP: "10.40.0.6")
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["vmId": foreignVM.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }

            // Happy path.
            let generationBefore = egress.generation
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["vmId": vm.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .ok)
                let body = try res.content.decode(FloatingIPResponse.self)
                #expect(body.vmId == vm.id)
                #expect(body.interfaceId == nic.id)
                #expect(body.fixedIP == "10.40.0.5")
                #expect(body.networkName == "egress-net")
            }
            let refreshedNetwork = try await LogicalNetwork.find(egress.id, on: app.db)
            #expect(refreshedNetwork!.generation == generationBefore + 1)

            // Second floating IP on the same NIC → 409.
            var secondId: UUID?
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                secondId = try res.content.decode(FloatingIPResponse.self).id
            }
            try await app.test(.POST, "/api/floating-ips/\(secondId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["vmId": vm.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            // Release while attached → 409; detach, then release succeeds.
            try await app.test(.DELETE, "/api/floating-ips/\(fipId!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/detach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let body = try res.content.decode(FloatingIPResponse.self)
                #expect(body.interfaceId == nil)
            }
            try await app.test(.DELETE, "/api/floating-ips/\(fipId!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            _ = user
        }
    }

    @Test("Concurrent Floating IP attachments advance one network generation each")
    func concurrentAttachmentsAdvanceConsecutiveGenerations() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            let network = LogicalNetwork(
                name: "concurrent-fip-net", subnet: "10.42.0.0/24", gateway: "10.42.0.1",
                projectID: try project.requireID(), externalAccess: true)
            try await network.save(on: app.db)
            let (firstVM, _) = try await self.createVMWithNIC(
                app: app, org: org, project: project, network: network, fixedIP: "10.42.0.5")
            let (secondVM, _) = try await self.createVMWithNIC(
                app: app, org: org, project: project, network: network, fixedIP: "10.42.0.6")

            func allocate() async throws -> UUID {
                var id: UUID?
                try await app.test(.POST, "/api/floating-ips") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode([
                        "poolId": pool.id.uuidString,
                        "projectId": try project.requireID().uuidString,
                    ])
                } afterResponse: { res in
                    #expect(res.status == .ok)
                    id = try res.content.decode(FloatingIPResponse.self).id
                }
                return try #require(id)
            }

            let firstFIP = try await allocate()
            let secondFIP = try await allocate()
            let startGeneration = network.generation

            async let firstAttach: Void = {
                try await app.test(.POST, "/api/floating-ips/\(firstFIP)/attach") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(["vmId": try firstVM.requireID().uuidString])
                } afterResponse: { res in
                    #expect(res.status == .ok)
                }
            }()
            async let secondAttach: Void = {
                try await app.test(.POST, "/api/floating-ips/\(secondFIP)/attach") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(["vmId": try secondVM.requireID().uuidString])
                } afterResponse: { res in
                    #expect(res.status == .ok)
                }
            }()
            _ = try await (firstAttach, secondAttach)

            let stored = try #require(try await LogicalNetwork.find(network.id, on: app.db))
            let storedFirst = try #require(try await FloatingIP.find(firstFIP, on: app.db))
            let storedSecond = try #require(try await FloatingIP.find(secondFIP, on: app.db))
            #expect(stored.generation == startGeneration + 2)
            #expect(storedFirst.$interface.id != nil)
            #expect(storedSecond.$interface.id != nil)
        }
    }

    /// Places the VM on a fresh agent at the fixture's site, which becomes the
    /// site's network controller if it has none.
    private func placeVM(_ vm: VM, app: Application, org: Organization) async throws {
        let agentID = try await TestDataBuilder(db: app.db).registerAgent(
            on: app, named: "agent-\(UUID().uuidString.prefix(8))", siteID: Self.fixtureSiteID,
            organizationScope: .organization(org.id!))
        let site = try #require(try await Site.find(Self.fixtureSiteID, on: app.db))
        if site.$networkControllerAgent.id == nil {
            site.$networkControllerAgent.id = UUID(uuidString: agentID)
            try await site.save(on: app.db)
        }
        vm.hypervisorId = agentID
        try await vm.save(on: app.db)
    }

    @Test("Attach is refused while the VM is unplaced")
    func attachUnplacedVMGate() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            let network = LogicalNetwork(
                name: "unplaced-net", subnet: "10.85.0.0/24", gateway: "10.85.0.1",
                projectID: try project.requireID(), externalAccess: true)
            try await network.save(on: app.db)
            let (vm, _) = try await self.createVMWithNIC(
                app: app, org: org, project: project, network: network, fixedIP: "10.85.0.5")
            // Simulate a scheduling-pending (or failed-placement) VM: the
            // scheduler has no floating-IP requirement, so an attach accepted
            // now could land on a host whose site realizes no NAT.
            vm.hypervisorId = nil
            try await vm.save(on: app.db)

            var fipId: UUID?
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                fipId = try res.content.decode(FloatingIPResponse.self).id
            }
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["vmId": vm.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("Attach is refused when the VM's site has no network controller")
    func attachNoControllerGate() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            let network = LogicalNetwork(
                name: "no-controller-net", subnet: "10.95.0.0/24", gateway: "10.95.0.1",
                projectID: try project.requireID(), externalAccess: true)
            try await network.save(on: app.db)
            let (vm, _) = try await self.createVMWithNIC(
                app: app, org: org, project: project, network: network, fixedIP: "10.95.0.5")

            // Move the hosting agent into a site with no designated
            // controller: assembly then sends *no* agent the network state,
            // so nothing would realize the NAT rule.
            let site = Site(name: "controllerless", organizationScope: .organization(org.id!))
            try await site.save(on: app.db)
            let agent = try #require(
                try await Agent.find(UUID(uuidString: vm.hypervisorId!), on: app.db))
            agent.$site.id = try site.requireID()
            try await agent.save(on: app.db)

            var fipId: UUID?
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                fipId = try res.content.decode(FloatingIPResponse.self).id
            }
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["vmId": vm.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            // Designating the host as controller unblocks it.
            site.$networkControllerAgent.id = agent.id
            try await site.save(on: app.db)
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["vmId": vm.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("Attach is refused when the site's network controller is long offline")
    func attachOfflineControllerGate() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            let network = LogicalNetwork(
                name: "offline-ctl-net", subnet: "10.96.0.0/24", gateway: "10.96.0.1",
                projectID: try project.requireID(), externalAccess: true)
            try await network.save(on: app.db)
            let (vm, _) = try await self.createVMWithNIC(
                app: app, org: org, project: project, network: network, fixedIP: "10.96.0.5")

            // A two-node site: the VM's host, plus a separate controller that
            // has gone quiet past the grace window. The controller is the agent
            // that would author the NAT rule, so nothing realizes it — issue
            // #833's cross-node case, distinct from having no controller at all.
            let site = Site(name: "offline-controller", organizationScope: .organization(org.id!))
            try await site.save(on: app.db)
            let host = try #require(try await Agent.find(UUID(uuidString: vm.hypervisorId!), on: app.db))
            host.$site.id = try site.requireID()
            try await host.save(on: app.db)

            let controllerID = try await TestDataBuilder(db: app.db).registerAgent(
                on: app, named: "fip-offline-ctl", siteID: site.id, organizationScope: .organization(org.id!))
            let controller = try #require(try await Agent.find(UUID(uuidString: controllerID), on: app.db))
            site.$networkControllerAgent.id = controller.id
            try await site.save(on: app.db)
            controller.lastHeartbeat = Date().addingTimeInterval(
                -(SiteNetworkAuthority.controllerOfflineGrace + 600))
            try await controller.save(on: app.db)

            var fipId: UUID?
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                fipId = try res.content.decode(FloatingIPResponse.self).id
            }
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["vmId": vm.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("fip-offline-ctl"))
            }

            // A heartbeat from the controller unblocks the same attach.
            controller.lastHeartbeat = Date()
            try await controller.save(on: app.db)
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["vmId": vm.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("System admins list floating IPs without per-project role bindings")
    func adminListBypass() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            // A system admin with no membership or binding anywhere: the admin
            // flag alone (the evaluator's tier-1 policy) must be enough to
            // allocate and to list, with and without an explicit project
            // filter.
            let bareAdmin = try await TestDataBuilder(db: app.db).createUser(
                username: "fip-bare-admin", email: "fip-bare-admin@example.com",
                displayName: "Bare Admin", isSystemAdmin: true)
            let bareAdminToken = try await bareAdmin.generateAPIKey(on: app.db)
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: bareAdminToken)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            try await app.test(.GET, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: bareAdminToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let addresses = try res.content.decode(PagedResponse<FloatingIPResponse>.self).items.map(\.address)
                #expect(addresses.contains("203.0.113.2"))
            }
            try await app.test(.GET, "/api/floating-ips?project_id=\(project.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: bareAdminToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let addresses = try res.content.decode(PagedResponse<FloatingIPResponse>.self).items.map(\.address)
                #expect(addresses.contains("203.0.113.2"))
            }
        }
    }

    @Test("Site deletion is refused while floating IP pools are pinned to it")
    func siteDeletePoolGuard() async throws {
        try await withFloatingIPTestApp { app, _, org, _, token in
            let site = Site(name: "pool-pinned-site", organizationScope: .organization(org.id!))
            try await site.save(on: app.db)
            try await app.test(.POST, "/api/floating-ip-pools") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "pinned", "cidr": "203.0.113.0/29",
                    "siteId": site.id!.uuidString,
                    "organizationId": org.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            // The FK would silently unpin the pool, bypassing overlap scoping.
            try await app.test(.DELETE, "/api/sites/\(site.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("Pinning a pool to a site requires manage permission on the site")
    func poolSitePinPermission() async throws {
        try await withFloatingIPTestApp { app, _, org, _, token in
            // The site belongs to a different organization: an admin of
            // `org` may create pools in their own scope but must not occupy
            // another tenant's site.
            let builder = TestDataBuilder(db: app.db)
            let foreignOrg = try await builder.createOrganization(name: "Pool Foreign Org")
            let site = Site(name: "gated-site", organizationScope: .organization(foreignOrg.id!))
            try await site.save(on: app.db)

            let member = try await builder.createUser(
                username: "poolmember",
                email: "poolmember@example.com",
                displayName: "Pool Member",
                isSystemAdmin: false
            )
            try await builder.addUserToOrganization(user: member, organization: org, role: "admin")
            let memberToken = try await member.generateAPIKey(on: app.db)

            try await app.test(.POST, "/api/floating-ip-pools") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: memberToken)
                try req.content.encode([
                    "name": "cross-tenant", "cidr": "203.0.113.0/29",
                    "siteId": site.id!.uuidString,
                    "organizationId": org.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }

            // Creation in the caller's own site is fine.
            try await app.test(.POST, "/api/floating-ip-pools") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: memberToken)
                try req.content.encode([
                    "name": "cross-tenant", "cidr": "203.0.113.0/29",
                    "siteId": Self.fixtureSiteID.uuidString,
                    "organizationId": org.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("Attach requires update permission on the target VM")
    func attachRequiresVMPermission() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            let network = LogicalNetwork(
                name: "vm-perm-net", subnet: "10.90.0.0/24", gateway: "10.90.0.1",
                projectID: try project.requireID(), externalAccess: true)
            try await network.save(on: app.db)
            let (vm, _) = try await self.createVMWithNIC(
                app: app, org: org, project: project, network: network, fixedIP: "10.90.0.5")

            // A user who holds the floating IP (a resource-level admin
            // binding) but nothing on
            // the VM must not be able to change the VM's exposure.
            let builder = TestDataBuilder(db: app.db)
            let member = try await builder.createUser(
                username: "fipmember",
                email: "fipmember@example.com",
                displayName: "FIP Member",
                isSystemAdmin: false
            )
            let memberToken = try await member.generateAPIKey(on: app.db)

            var fipId: UUID?
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .ok)
                fipId = try res.content.decode(FloatingIPResponse.self).id
            }
            try await RoleBindingService.grant(
                principalType: .user, principalID: member.id!, role: .admin,
                nodeType: .floatingIP, nodeID: fipId!, createdBy: nil, on: app.db)

            try await app.test(.POST, "/api/floating-ips/\(fipId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: memberToken)
                try req.content.encode(["vmId": vm.id!.uuidString])
            } afterResponse: { res in
                // 404, not 403: the refusal must not tell a caller with no
                // rights on this VM that the id names a real one (issue #881).
                // `VMAttachTargetDisclosureTests` pins the indistinguishability.
                #expect(res.status == .notFound)
            }

            // Editor on the VM itself flips the verdict.
            try await RoleBindingService.grant(
                principalType: .user, principalID: member.id!, role: .editor,
                nodeType: .virtualMachine, nodeID: vm.id!, createdBy: nil, on: app.db)
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: memberToken)
                try req.content.encode(["vmId": vm.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("Disabling a network's external access is refused while floating IPs are attached")
    func externalAccessDisableGuard() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            let network = LogicalNetwork(
                name: "egress-guard-net", subnet: "10.60.0.0/24", gateway: "10.60.0.1",
                projectID: try project.requireID(), externalAccess: true)
            try await network.save(on: app.db)
            let (vm, _) = try await self.createVMWithNIC(
                app: app, org: org, project: project, network: network, fixedIP: "10.60.0.5")

            var fipId: UUID?
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                fipId = try res.content.decode(FloatingIPResponse.self).id
            }
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["vmId": vm.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            // Turning egress off would silently drop the attached FIP's NAT.
            try await app.test(.PUT, "/api/networks/\(network.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["externalAccess": false])
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            // Detach, then the same update succeeds.
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/detach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            try await app.test(.PUT, "/api/networks/\(network.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["externalAccess": false])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("A load balancer keeps its network's external access and addressing in place")
    func loadBalancerNetworkGuards() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            let projectID = try project.requireID()
            let network = LogicalNetwork(
                name: "lb-guard-net", subnet: "10.61.0.0/24", gateway: "10.61.0.1",
                projectID: projectID, externalAccess: true)
            try await network.save(on: app.db)
            let networkID = try network.requireID()
            let loadBalancer = LoadBalancer(
                name: "guarding", projectID: projectID, logicalNetworkID: networkID,
                vip: "10.61.0.2", protocolName: .tcp)
            try await loadBalancer.save(on: app.db)
            let address = FloatingIP(
                poolID: pool.id, address: "203.0.113.5", projectID: projectID,
                loadBalancerID: try loadBalancer.requireID())
            try await address.save(on: app.db)

            func update(_ body: UpdateNetworkRequest, expecting status: HTTPStatus) async throws {
                try await app.test(.PUT, "/api/networks/\(networkID)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(body)
                } afterResponse: { res in
                    #expect(res.status == status)
                }
            }
            try await update(UpdateNetworkRequest(externalAccess: false), expecting: .conflict)
            try await update(
                UpdateNetworkRequest(subnet: "10.62.0.0/24", gateway: "10.62.0.1"), expecting: .conflict)
            try await update(UpdateNetworkRequest(gateway: "10.61.0.254"), expecting: .conflict)

            // Detached and deleted, neither stands in the way any more.
            address.$loadBalancer.id = nil
            try await address.save(on: app.db)
            try await update(UpdateNetworkRequest(externalAccess: false), expecting: .ok)
            try await loadBalancer.delete(on: app.db)
            try await update(
                UpdateNetworkRequest(subnet: "10.62.0.0/24", gateway: "10.62.0.1"), expecting: .ok)
        }
    }

    @Test("Each site's topology carries only its own floating IPs")
    func floatingIPsAreScopedToTheSite() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            let projectID = try project.requireID()
            let assembler = app.desiredStateAssembler

            // Two hosts, each with a VM and a load balancer on its own network.
            var scopes: [(agentID: String, networkID: UUID)] = []
            for index in 1...2 {
                let network = LogicalNetwork(
                    name: "scoped-\(index)", subnet: "10.8\(index).0.0/24", gateway: "10.8\(index).0.1",
                    projectID: projectID, externalAccess: true)
                try await network.save(on: app.db)
                let networkID = try network.requireID()
                let (vm, nic) = try await self.createVMWithNIC(
                    app: app, org: org, project: project, network: network, fixedIP: "10.8\(index).0.5")
                let agentID = try #require(vm.hypervisorId)
                try await FloatingIP(
                    poolID: pool.id, address: "203.0.113.\(2 * index)", projectID: projectID,
                    interfaceID: try nic.requireID()
                ).save(on: app.db)
                let loadBalancer = LoadBalancer(
                    name: "scoped-\(index)", projectID: projectID, logicalNetworkID: networkID,
                    vip: "10.8\(index).0.6", protocolName: .tcp)
                try await loadBalancer.save(on: app.db)
                try await FloatingIP(
                    poolID: pool.id, address: "203.0.113.\(2 * index + 1)", projectID: projectID,
                    loadBalancerID: try loadBalancer.requireID()
                ).save(on: app.db)
                scopes.append((agentID, networkID))
            }

            for (offset, scope) in scopes.enumerated() {
                let index = offset + 1
                let byNetwork = try await assembler.desiredFloatingIPs(
                    forAgentIDs: [scope.agentID], networkIDs: [scope.networkID], on: app.db)
                #expect(Set(byNetwork.keys) == [scope.networkID])
                let floatingIPs = byNetwork[scope.networkID] ?? []
                #expect(floatingIPs.map(\.externalIp) == ["203.0.113.\(2 * index)", "203.0.113.\(2 * index + 1)"])
                #expect(floatingIPs.map(\.logicalIp) == ["10.8\(index).0.5", "10.8\(index).0.6"])
            }

            // A NIC that is being detached loses its rule; the load balancer keeps its own.
            let detaching = try #require(
                try await VMNetworkInterface.query(on: app.db)
                    .filter(\.$logicalNetwork.$id == scopes[0].networkID).first())
            detaching.detachGeneration = 1
            try await detaching.save(on: app.db)
            let remaining = try await assembler.desiredFloatingIPs(
                forAgentIDs: [scopes[0].agentID], networkIDs: [scopes[0].networkID], on: app.db)
            #expect(remaining[scopes[0].networkID]?.map(\.externalIp) == ["203.0.113.3"])
        }
    }

    @Test("Moving a pool between sites is refused while addresses are attached")
    func poolSiteMoveGuard() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            let network = LogicalNetwork(
                name: "site-move-net", subnet: "10.70.0.0/24", gateway: "10.70.0.1",
                projectID: try project.requireID(), externalAccess: true)
            try await network.save(on: app.db)
            let (vm, _) = try await self.createVMWithNIC(
                app: app, org: org, project: project, network: network, fixedIP: "10.70.0.5")

            var fipId: UUID?
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                fipId = try res.content.decode(FloatingIPResponse.self).id
            }
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["vmId": vm.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            let site = Site(name: "move-target", organizationScope: .organization(org.id!))
            try await site.save(on: app.db)

            // Moving the pool to another site while an address is attached
            // would strand the attachment.
            try await app.test(.PUT, "/api/floating-ip-pools/\(pool.id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["siteId": site.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            // Detached, the move goes through.
            try await app.test(.POST, "/api/floating-ips/\(fipId!)/detach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
            try await app.test(.PUT, "/api/floating-ip-pools/\(pool.id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["siteId": site.id!.uuidString])
            } afterResponse: { res in
                #expect(res.status == .ok)
                let body = try res.content.decode(FloatingIPPoolResponse.self)
                #expect(body.siteId == site.id)
            }
        }
    }

    @Test("Moving a pool between sites is refused while an address fronts a load balancer")
    func poolSiteMoveGuardForLoadBalancers() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            let network = LogicalNetwork(
                name: "lb-move-net", subnet: "10.71.0.0/24", gateway: "10.71.0.1",
                projectID: try project.requireID(), externalAccess: true)
            try await network.save(on: app.db)
            let loadBalancer = LoadBalancer(
                name: "web", projectID: try project.requireID(), logicalNetworkID: try network.requireID(),
                vip: "10.71.0.10", protocolName: .tcp)
            try await loadBalancer.save(on: app.db)

            var fipId: UUID?
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                fipId = try res.content.decode(FloatingIPResponse.self).id
            }
            // Attached in the database: the attach route also needs a live
            // network controller, which this guard doesn't depend on.
            let floatingIP = try #require(try await FloatingIP.find(try #require(fipId), on: app.db))
            floatingIP.$loadBalancer.id = try loadBalancer.requireID()
            try await floatingIP.save(on: app.db)

            let site = Site(name: "lb-move-target", organizationScope: .organization(org.id!))
            try await site.save(on: app.db)
            let movePool = { (expected: HTTPStatus) in
                try await app.test(.PUT, "/api/floating-ip-pools/\(pool.id)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(["siteId": site.id!.uuidString])
                } afterResponse: { res in
                    #expect(res.status == expected)
                }
            }

            try await movePool(.conflict)
            #expect(try await FloatingIPPool.find(pool.id, on: app.db)?.$site.id == Self.fixtureSiteID)

            floatingIP.$loadBalancer.id = nil
            try await floatingIP.save(on: app.db)
            try await movePool(.ok)
        }
    }

    @Test("Pool deletion is refused while addresses are allocated")
    func poolDeleteGuard() async throws {
        try await withFloatingIPTestApp { app, _, org, project, token in
            let pool = try await self.createPool(app: app, org: org, token: token)
            var fipId: UUID?
            try await app.test(.POST, "/api/floating-ips") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["poolId": pool.id.uuidString, "projectId": project.id!.uuidString])
            } afterResponse: { res in
                fipId = try res.content.decode(FloatingIPResponse.self).id
            }

            try await app.test(.DELETE, "/api/floating-ip-pools/\(pool.id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            try await app.test(.DELETE, "/api/floating-ips/\(fipId!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            try await app.test(.DELETE, "/api/floating-ip-pools/\(pool.id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
        }
    }
}

/// Network fixtures unrelated to site behavior use the suite's real default
/// site. Tests that exercise cross-site guards pass their site explicitly.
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
            siteID: FloatingIPControllerTests.fixtureSiteID)
    }
}
