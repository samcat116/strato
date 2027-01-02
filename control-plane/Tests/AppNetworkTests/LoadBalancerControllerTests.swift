import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("Load Balancer Controller Tests", .serialized, .postgresFixture)
final class LoadBalancerControllerTests {
    private func withLoadBalancerTestApp(
        _ test: (Application, Organization, Project, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "lbuser",
                email: "lb@example.com",
                displayName: "Load Balancer User",
                isSystemAdmin: true)
            let organization = try await builder.createOrganization(name: "LB Org")
            try await builder.addUserToOrganization(
                user: user, organization: organization, role: "admin")
            user.currentOrganizationId = try organization.requireID()
            try await user.save(on: app.db)
            let project = try await builder.createProject(
                name: "LB Project",
                description: "Project for load-balancer tests",
                organization: organization)
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, organization, project, token)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("A VM backend must use a network pinned to the load balancer site")
    func rejectsCrossSiteBackend() async throws {
        try await withLoadBalancerTestApp { app, organization, project, token in
            let projectID = try project.requireID()
            let organizationID = try organization.requireID()
            let siteA = Site(
                name: "site-a", organizationScope: .organization(organizationID))
            let siteB = Site(
                name: "site-b", organizationScope: .organization(organizationID))
            try await siteA.save(on: app.db)
            try await siteB.save(on: app.db)

            let vipNetwork = LogicalNetwork(
                name: "vip-network",
                subnet: "10.10.0.0/24",
                gateway: "10.10.0.1",
                projectID: projectID,
                siteID: try siteA.requireID())
            let remoteBackendNetwork = LogicalNetwork(
                name: "remote-backends",
                subnet: "10.20.0.0/24",
                gateway: "10.20.0.1",
                projectID: projectID,
                siteID: try siteB.requireID())
            try await vipNetwork.save(on: app.db)
            try await remoteBackendNetwork.save(on: app.db)

            let loadBalancer = LoadBalancer(
                name: "api",
                projectID: projectID,
                logicalNetworkID: try vipNetwork.requireID(),
                vip: "10.10.0.10",
                protocolName: .tcp)
            try await loadBalancer.save(on: app.db)

            let vm = try await TestDataBuilder(db: app.db).createVM(
                name: "remote-backend", project: project)
            let nic = VMNetworkInterface(
                vmID: try vm.requireID(),
                logicalNetworkID: try remoteBackendNetwork.requireID(),
                macAddress: MACAllocator.generateCandidate().description)
            try await nic.save(on: app.db)
            try await VMInterfaceAddress(
                interfaceID: try nic.requireID(),
                logicalNetworkID: try remoteBackendNetwork.requireID(),
                family: .ipv4,
                address: "10.20.0.20",
                prefixLength: 24,
                gateway: remoteBackendNetwork.gateway
            ).save(on: app.db)

            try await app.test(
                .POST,
                "/api/load-balancers/\(try loadBalancer.requireID())/backends"
            ) { request in
                request.headers.bearerAuthorization = BearerAuthorization(token: token)
                try request.content.encode(
                    CreateLoadBalancerBackendRequest(
                        vmId: try vm.requireID(), nicIndex: 0, ipAddress: nil))
            } afterResponse: { response in
                #expect(response.status == .conflict)
                let body = response.body.string
                #expect(body.contains("pinned to a different site"))
            }

            #expect(try await LoadBalancerBackend.query(on: app.db).count() == 0)
            let unchanged = try #require(
                try await LoadBalancer.find(try loadBalancer.requireID(), on: app.db))
            #expect(unchanged.generation == 1)
        }
    }

    @Test("A load balancer needs a network with IPv4")
    func refusesNetworkWithoutIPv4() async throws {
        try await withLoadBalancerTestApp { app, organization, project, token in
            let site = Site(name: "six-site", organizationScope: .organization(try organization.requireID()))
            try await site.save(on: app.db)
            let network = LogicalNetwork(
                name: "six", subnet: nil, gateway: nil, subnet6: "fd00:66::/64", gateway6: "fd00:66::1",
                projectID: try project.requireID(), siteID: try site.requireID())
            try await network.save(on: app.db)
            try await app.test(.POST, "/api/load-balancers") { request in
                request.headers.bearerAuthorization = BearerAuthorization(token: token)
                try request.content.encode(
                    CreateLoadBalancerRequest(
                        name: "api", projectId: try project.requireID(), logicalNetworkId: try network.requireID(),
                        protocol: .tcp, healthCheck: nil))
            } afterResponse: { response in
                #expect(response.status == .conflict, "\(response.body.string)")
                #expect(response.body.string.contains("Load balancers need IPv4"))
            }
            #expect(try await LoadBalancer.query(on: app.db).count() == 0)
        }
    }

    @Test("Deleting a load balancer advances its network generation")
    func deleteAdvancesNetworkGeneration() async throws {
        try await withLoadBalancerTestApp { app, organization, project, token in
            let organizationID = try organization.requireID()
            let projectID = try project.requireID()
            let site = Site(
                name: "delete-site", organizationScope: .organization(organizationID))
            try await site.save(on: app.db)

            let network = LogicalNetwork(
                name: "delete-network",
                subnet: "10.30.0.0/24",
                gateway: "10.30.0.1",
                projectID: projectID,
                siteID: try site.requireID())
            try await network.save(on: app.db)

            let loadBalancer = LoadBalancer(
                name: "delete-api",
                projectID: projectID,
                logicalNetworkID: try network.requireID(),
                vip: "10.30.0.10",
                protocolName: .tcp)
            try await loadBalancer.save(on: app.db)

            let pool = FloatingIPPool(
                name: "delete-public",
                cidr: "203.0.113.0/24",
                gateway: "203.0.113.1",
                siteID: try site.requireID(),
                organizationScope: .organization(organizationID))
            try await pool.save(on: app.db)
            let floatingIP = FloatingIP(
                poolID: try pool.requireID(),
                address: "203.0.113.10",
                projectID: projectID,
                loadBalancerID: try loadBalancer.requireID())
            try await floatingIP.save(on: app.db)

            try await app.test(
                .DELETE, "/api/load-balancers/\(try loadBalancer.requireID())"
            ) { request in
                request.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { response in
                #expect(response.status == .noContent)
            }

            let reloadedNetwork = try #require(
                try await LogicalNetwork.find(try network.requireID(), on: app.db))
            #expect(reloadedNetwork.generation == 2)
            #expect(try await LoadBalancer.find(try loadBalancer.requireID(), on: app.db) == nil)

            let reservedFloatingIP = try #require(
                try await FloatingIP.find(try floatingIP.requireID(), on: app.db))
            #expect(reservedFloatingIP.$loadBalancer.id == nil)
        }
    }

    @Test("Listener and backend mutations advance the parent generation atomically")
    func membershipMutationsAdvanceGeneration() async throws {
        try await withLoadBalancerTestApp { app, organization, project, token in
            let site = Site(name: "membership-site", organizationScope: .organization(try organization.requireID()))
            try await site.save(on: app.db)
            let network = LogicalNetwork(
                name: "membership-network", subnet: "10.40.0.0/24", gateway: "10.40.0.1",
                projectID: try project.requireID(), siteID: try site.requireID())
            try await network.save(on: app.db)
            let loadBalancer = LoadBalancer(
                name: "membership-api", projectID: try project.requireID(), logicalNetworkID: try network.requireID(),
                vip: "10.40.0.10", protocolName: .tcp)
            try await loadBalancer.save(on: app.db)
            let id = try loadBalancer.requireID()
            let path = "/api/load-balancers/\(id)"

            try await app.test(.POST, "\(path)/listeners") { request in
                request.headers.bearerAuthorization = BearerAuthorization(token: token)
                try request.content.encode(CreateLoadBalancerListenerRequest(port: 80, backendPort: 8080))
            } afterResponse: { response in
                #expect(response.status == .ok)
            }
            let listener = try #require(try await LoadBalancerListener.query(on: app.db).first())
            let listenerID = try listener.requireID()
            try await app.test(.PUT, "\(path)/listeners/\(listenerID)") { request in
                request.headers.bearerAuthorization = BearerAuthorization(token: token)
                try request.content.encode(UpdateLoadBalancerListenerRequest(port: 80, backendPort: 8081))
            } afterResponse: { response in
                #expect(response.status == .ok)
            }
            let updatedListener = try #require(try await LoadBalancerListener.find(listenerID, on: app.db))
            #expect(updatedListener.backendPort == 8081)
            try await app.test(.DELETE, "\(path)/listeners/\(listenerID)") { request in
                request.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { response in
                #expect(response.status == .noContent)
            }

            for expectedStatus: HTTPResponseStatus in [.ok, .conflict] {
                try await app.test(.POST, "\(path)/backends") { request in
                    request.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try request.content.encode(
                        CreateLoadBalancerBackendRequest(vmId: nil, nicIndex: nil, ipAddress: "10.40.0.20"))
                } afterResponse: { response in
                    #expect(response.status == expectedStatus)
                }
                let current = try #require(try await LoadBalancer.find(id, on: app.db))
                // The rejected duplicate rolls the early parent bump back.
                #expect(current.generation == 5)
            }
            let backend = try #require(try await LoadBalancerBackend.query(on: app.db).first())
            let removal = "\(path)/backends/\(try backend.requireID())"
            try await app.test(.DELETE, removal) { request in
                request.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { response in
                #expect(response.status == .noContent)
            }
            let current = try #require(try await LoadBalancer.find(id, on: app.db))
            #expect(current.generation == 6)
            #expect(current.observedState == .pending)
            #expect(try await LoadBalancerListener.query(on: app.db).count() == 0)
            #expect(try await LoadBalancerBackend.query(on: app.db).count() == 0)

            // A delayed retry of the original removal must not target a replacement at the same IP.
            async let addReplacement: Void = {
                try await app.test(.POST, "\(path)/backends") { request in
                    request.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try request.content.encode(
                        CreateLoadBalancerBackendRequest(vmId: nil, nicIndex: nil, ipAddress: "10.40.0.20"))
                } afterResponse: { response in
                    #expect(response.status == .ok)
                }
            }()
            async let retryRemoval: Void = {
                try await app.test(.DELETE, removal) { request in
                    request.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { response in
                    #expect(response.status == .notFound)
                }
            }()
            _ = try await (addReplacement, retryRemoval)
            let replacement = try #require(try await LoadBalancerBackend.query(on: app.db).first())
            #expect(replacement.id != backend.id)
            let afterRetry = try #require(try await LoadBalancer.find(id, on: app.db))
            #expect(afterRetry.generation == 7)
        }
    }

    @Test("Retirement counts fresh offline samples at one generation and requires an online peer")
    func cooperativeRetirement() async throws {
        try await withLoadBalancerTestApp { app, organization, project, token in
            let builder = TestDataBuilder(db: app.db)
            let site = Site(name: "retire-site", organizationScope: .organization(try organization.requireID()))
            try await site.save(on: app.db)
            let controller = try await builder.createAgent(named: "controller", siteID: site.requireID())
            site.$networkControllerAgent.id = try controller.requireID()
            try await site.save(on: app.db)
            let network = LogicalNetwork(
                name: "retire-network", subnet: "10.50.0.0/24", gateway: "10.50.0.1",
                projectID: try project.requireID(), siteID: try site.requireID())
            try await network.save(on: app.db)
            let lb = LoadBalancer(
                name: "api", projectID: try project.requireID(), logicalNetworkID: try network.requireID(),
                vip: "10.50.0.10", protocolName: .tcp,
                healthCheck: .init(
                    enabled: true, intervalSeconds: 2, timeoutSeconds: 1, successThreshold: 1, failureThreshold: 2))
            try await lb.save(on: app.db)
            let id = try lb.requireID()
            let listener = LoadBalancerListener(loadBalancerID: id, port: 80, backendPort: 8080)
            try await listener.save(on: app.db)

            func attach(_ name: String) async throws -> UUID {
                let vm = try await builder.createVM(name: name, project: project)
                let nic = VMNetworkInterface(
                    vmID: try vm.requireID(), logicalNetworkID: try network.requireID(),
                    macAddress: MACAllocator.generateCandidate().description)
                try await nic.save(on: app.db)
                let backend = LoadBalancerBackend(loadBalancerID: id, interfaceID: try nic.requireID())
                try await backend.save(on: app.db)
                return try backend.requireID()
            }
            let target = try await attach("old")
            let peer = try await attach("peer")
            let path = "/api/load-balancers/\(id)"
            func attempt(_ expected: HTTPStatus, generation: Int = 1, grace: Int = 5) async throws {
                let url = "\(path)/backends/\(target)/retire?generation=\(generation)&graceSeconds=\(grace)"
                try await app.test(.POST, url) { request in
                    request.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { response in
                    #expect(response.status == expected)
                }
            }
            let now = Date()
            func sample(
                _ secondsAgo: Double, _ health: ObservedLoadBalancerBackendHealth = .offline,
                other: ObservedLoadBalancerBackendHealth = .online, generation: Int64 = 1
            ) async throws {
                let date = now.addingTimeInterval(-secondsAgo)
                let observation = ObservedLoadBalancerState(
                    id: id, observedGeneration: generation, status: .active,
                    backends: [
                        .init(id: target, healthStatus: health, lastCheckedAt: date),
                        .init(id: peer, healthStatus: other, lastCheckedAt: date),
                    ])
                try await ObservedStateApplier(app: app).applyObservedLoadBalancers(
                    [observation], reportedBy: controller.requireID().uuidString, on: app.db)
            }

            try await attempt(.badRequest, grace: 0)
            try await attempt(.badRequest, grace: 3601)
            try await sample(130)
            try await sample(120)
            try await attempt(.accepted)  // expired
            try await sample(45)
            try await attempt(.accepted)  // controller gap
            try await sample(40, .unknown)
            try await sample(39)
            try await attempt(.accepted)  // missing monitor broke the streak
            try await sample(30, other: .offline)
            try await attempt(.accepted)  // no healthy peer
            try await sample(28, .online)
            try await sample(26)
            try await attempt(.accepted)  // recovery broke the streak
            try await sample(20)

            try await app.test(.PUT, "\(path)/listeners/\(try listener.requireID())") { request in
                request.headers.bearerAuthorization = BearerAuthorization(token: token)
                try request.content.encode(UpdateLoadBalancerListenerRequest(port: 80, backendPort: 8081))
            } afterResponse: { response in
                #expect(response.status == .ok)
            }
            try await attempt(.conflict)
            try await attempt(.accepted, generation: 2)
            try await sample(19, generation: 2)
            try await attempt(.accepted, generation: 2)
            try await sample(13, generation: 2)
            site.$networkControllerAgent.id = nil
            try await site.save(on: app.db)
            site.$networkControllerAgent.id = try controller.requireID()
            try await site.save(on: app.db)
            try await attempt(.accepted, generation: 2)  // same agent, new tenure
            try await sample(12, generation: 2)
            try await attempt(.accepted, generation: 2)
            try await sample(6, generation: 2)
            // A replica from before the migration can only update the old columns.
            try await LoadBalancerBackend.query(on: app.db).filter(\.$loadBalancer.$id == id)
                .set(\.$lastHealthCheckAt, to: now.addingTimeInterval(-5)).update()
            try await attempt(.accepted, generation: 2)
            try await sample(4, generation: 2)
            try await attempt(.accepted, generation: 2)
            try await sample(1, generation: 2)
            try await attempt(.noContent, generation: 2, grace: 2)
            try await attempt(.conflict, generation: 2)
            let current = try #require(try await LoadBalancer.find(id, on: app.db))
            #expect(current.generation == 3)
            #expect(current.observedState == .pending)
            #expect(try await LoadBalancerBackend.find(target, on: app.db) == nil)
            #expect(try await LoadBalancerBackend.find(peer, on: app.db) != nil)
        }
    }

    @Test("GET follows same-generation monitor changes and expires stale evidence")
    func backendHealthChanges() async throws {
        try await withLoadBalancerTestApp { app, organization, project, token in
            let builder = TestDataBuilder(db: app.db)
            let site = Site(name: "health-site", organizationScope: .organization(try organization.requireID()))
            try await site.save(on: app.db)
            let controller = try await builder.createAgent(named: "controller", siteID: site.requireID())
            site.$networkControllerAgent.id = try controller.requireID()
            try await site.save(on: app.db)
            let network = LogicalNetwork(
                name: "health-network", subnet: "10.50.0.0/24", gateway: "10.50.0.1",
                projectID: try project.requireID(), siteID: try site.requireID())
            try await network.save(on: app.db)
            let lb = LoadBalancer(
                name: "api", projectID: try project.requireID(), logicalNetworkID: try network.requireID(),
                vip: "10.50.0.10", protocolName: .tcp,
                healthCheck: .init(
                    enabled: true, intervalSeconds: 2, timeoutSeconds: 1, successThreshold: 1, failureThreshold: 2))
            try await lb.save(on: app.db)
            let id = try lb.requireID()
            let listener = LoadBalancerListener(loadBalancerID: id, port: 80, backendPort: 80)
            try await listener.save(on: app.db)
            let vm = try await builder.createVM(name: "http", project: project)
            let nic = VMNetworkInterface(
                vmID: try vm.requireID(), logicalNetworkID: try network.requireID(),
                macAddress: MACAllocator.generateCandidate().description)
            try await nic.save(on: app.db)
            let backend = LoadBalancerBackend(loadBalancerID: id, interfaceID: try nic.requireID())
            try await backend.save(on: app.db)
            let backendID = try backend.requireID()

            let checks: [(ObservedLoadBalancerBackendHealth, Date?, LoadBalancerBackendHealth)] = [
                (.online, Date().addingTimeInterval(-120), .unknown),
                (.online, Date(), .online), (.offline, Date(), .offline),
                (.unknown, nil, .unknown), (.online, Date(), .online),
            ]
            for (health, checkedAt, expected) in checks {
                let report = ObservedStateReport(
                    agentId: try controller.requireID().uuidString, vms: [], resources: controller.resources,
                    loadBalancers: [
                        .init(
                            id: id, observedGeneration: 1, status: .active,
                            backends: [.init(id: backendID, healthStatus: health, lastCheckedAt: checkedAt)])
                    ])
                try await ObservedStateApplier(app: app).apply(report, at: ClusterClock.read(on: app.db))
                try await app.test(.GET, "/api/load-balancers/\(id)") { request in
                    request.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { response in
                    #expect(response.status == .ok)
                    let body = try response.content.decode(LoadBalancerResponse.self)
                    #expect(body.observedGeneration == 1)
                    #expect(body.generation == 1)
                    #expect(body.backends.map(\.healthStatus) == [expected])
                }
            }

            // A fresh verdict on port 80 cannot describe the replacement port.
            let path = "/api/load-balancers/\(id)"
            let listenerID = try listener.requireID()
            try await app.test(.PUT, "\(path)/listeners/\(listenerID)") { request in
                request.headers.bearerAuthorization = BearerAuthorization(token: token)
                try request.content.encode(UpdateLoadBalancerListenerRequest(port: 80, backendPort: 8081))
            } afterResponse: { response in
                #expect(response.status == .ok)
            }
            try await app.test(.GET, path) { request in
                request.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { response in
                #expect(response.status == .ok)
                let body = try response.content.decode(LoadBalancerResponse.self)
                #expect(body.generation == 2)
                #expect(body.backends.map(\.healthStatus) == [.unknown])
            }
            try await app.test(.GET, "\(path)/backends") { request in
                request.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { response in
                #expect(response.status == .ok)
                let backends = try response.content.decode([LoadBalancerBackendResponse].self)
                #expect(backends.map(\.healthStatus) == [.unknown])
            }
        }
    }

    @Test("Deleting a VM or detaching its interface removes the backend, and address backends stay")
    func backendsGoWithTheirInterface() async throws {
        try await withLoadBalancerTestApp { app, organization, project, token in
            let projectID = try project.requireID()
            let site = Site(name: "backend-site", organizationScope: .organization(try organization.requireID()))
            try await site.save(on: app.db)
            let network = LogicalNetwork(
                name: "backend-network", subnet: "10.50.0.0/24", gateway: "10.50.0.1",
                projectID: projectID, siteID: try site.requireID())
            try await network.save(on: app.db)
            let loadBalancer = LoadBalancer(
                name: "backend-api", projectID: projectID, logicalNetworkID: try network.requireID(),
                vip: "10.50.0.10", protocolName: .tcp)
            try await loadBalancer.save(on: app.db)
            let loadBalancerID = try loadBalancer.requireID()

            let builder = TestDataBuilder(db: app.db)
            func addBackend(vmNamed name: String) async throws -> (VM, VMNetworkInterface) {
                let vm = try await builder.createVM(name: name, project: project)
                let nic = VMNetworkInterface(
                    vmID: try vm.requireID(), logicalNetworkID: try network.requireID(),
                    macAddress: MACAllocator.generateCandidate().description)
                try await nic.save(on: app.db)
                let backend = LoadBalancerBackend(
                    loadBalancerID: loadBalancerID, interfaceID: try nic.requireID())
                backend.healthStatus = .online
                try await backend.save(on: app.db)
                return (vm, nic)
            }
            let (deletedVM, _) = try await addBackend(vmNamed: "deleted")
            let (_, detachedNIC) = try await addBackend(vmNamed: "detached")
            let (keptVM, _) = try await addBackend(vmNamed: "kept")
            try await LoadBalancerBackend(loadBalancerID: loadBalancerID, address: "10.50.0.20").save(on: app.db)

            try await deletedVM.delete(on: app.db)
            try await detachedNIC.delete(on: app.db)

            let keptVMID = try keptVM.requireID()
            try await app.test(.GET, "/api/load-balancers/\(loadBalancerID)/backends") { request in
                request.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { response in
                #expect(response.status == .ok)
                let backends = try response.content.decode([LoadBalancerBackendResponse].self)
                #expect(backends.map(\.vmId) == [keptVMID, nil])
                #expect(backends.map(\.ipAddress) == [nil, "10.50.0.20"])
            }
        }
    }
}
