import AppTestSupport
import Fluent
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// Park actual API requests on project network admission. Only release once
/// both have reached the lock, not after a timing-dependent sleep.
@Suite("Floating IP mutation races", .serialized, .postgresFixture)
struct FloatingIPMutationRaceTests {
    enum Race: String, CaseIterable, Sendable {
        case attachRelease, differentAttachTargets, sameAttachTarget, detachAttach, attachDisableEgress
    }

    private static func waitForWaiters(_ count: Int, projectID: UUID, on db: any Database) async throws -> Bool {
        let key = AdvisoryLockKey.object(.projectNetwork, id: projectID)
        let sql = try #require(db as? any SQLDatabase)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            let waiting = try await sql.raw(
                """
                SELECT count(*)::int AS waiting FROM pg_locks
                WHERE locktype = 'advisory' AND NOT granted AND objsubid = 2
                  AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
                  AND classid::bigint = \(bind: Int64(key.namespace.rawValue))
                  AND objid::bigint = \(bind: Int64(UInt32(bitPattern: key.objectDigest)))
                """
            ).first(decodingColumn: "waiting", as: Int.self)
            if waiting == count { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private static func status(
        app: Application, token: String, method: HTTPMethod, path: String,
        body: [String: String]? = nil
    ) async throws -> HTTPStatus {
        var status = HTTPStatus.internalServerError
        try await app.test(method, path) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            if let body { try req.content.encode(body) }
        } afterResponse: { res in
            status = res.status
        }
        return status
    }

    @Test("Attachment mutations serialize with each other and egress changes", arguments: Race.allCases)
    func mutations(race: Race) async throws {
        let app = try await Application.makeForTesting(maxConnectionsPerEventLoop: 8)
        do {
            try await configure(app)
            try await Self.exercise(race, app: app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private static func exercise(_ race: Race, app: Application) async throws {
        let builder = TestDataBuilder(db: app.db)
        let user = try await builder.createUser(isSystemAdmin: true)
        let org = try await builder.createOrganization()
        try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
        user.currentOrganizationId = try org.requireID()
        try await user.save(on: app.db)
        let token = try await user.generateAPIKey(on: app.db)
        let project = try await builder.createProject(name: "fip-race", description: "race", organization: org)
        let projectID = try project.requireID()
        let site = Site(name: "fip-race", organizationScope: .organization(try org.requireID()))
        try await site.save(on: app.db)
        let siteID = try site.requireID()
        let network = try await builder.createNetwork(
            name: "fip-race", project: project, subnet: "10.42.0.0/24", gateway: "10.42.0.1", site: site)
        network.resolverEnabled = false
        try await network.save(on: app.db)
        let networkID = try network.requireID()

        let now = Date()
        let agent = try await app.agentService.registerAgent(
            AgentRegisterMessage(
                agentId: "fip-race",
                hostname: "fip-race-host",
                version: "1.0.0",
                resources: AgentResources(
                    totalCPU: 8, availableCPU: 8,
                    totalMemory: 1 << 33, availableMemory: 1 << 33,
                    totalDisk: 1 << 39, availableDisk: 1 << 39),
                networkCapability: .overlay,
                protocolOffer: .with { $0.major = UInt32(AgentProtocolCompatibility.major) },
                dependencyObservations: [
                    NodeDependencyObservation(
                        id: .ovnOvs, role: .networking, desiredState: .required, ownership: .observeOnly,
                        supervisorState: .active, compatibility: .compatible, functionalState: .healthy,
                        checkedAt: now, lastHealthyAt: now, affectedCapabilities: [.overlayNetworking])
                ]),
            agentName: "fip-race", siteID: siteID, organizationScope: .organization(try org.requireID()))
        site.$networkControllerAgent.id = agent
        try await site.save(on: app.db)

        let vm = try await builder.createVM(name: "fip-race-vm", project: project)
        vm.hypervisorId = agent.uuidString
        try await vm.save(on: app.db)
        let vmID = try vm.requireID()
        let nic = VMNetworkInterface(
            vmID: vmID, logicalNetworkID: networkID, macAddress: MACAllocator.generateCandidate().description)
        try await nic.save(on: app.db)
        let nicID = try nic.requireID()
        try await VMInterfaceAddress(
            interfaceID: nicID, logicalNetworkID: networkID, family: .ipv4,
            address: "10.42.0.5", prefixLength: 24, gateway: network.gateway
        ).save(on: app.db)

        let lb = LoadBalancer(
            name: "fip-race-lb", projectID: projectID, logicalNetworkID: networkID,
            vip: "10.42.0.6", protocolName: .tcp)
        try await lb.save(on: app.db)
        let lbID = try lb.requireID()

        let pool = FloatingIPPool(
            name: "edge", cidr: "203.0.113.0/29", siteID: siteID,
            organizationScope: .organization(try org.requireID()))
        try await pool.save(on: app.db)
        let ip = FloatingIP(
            poolID: try pool.requireID(), address: "203.0.113.2", projectID: projectID,
            interfaceID: race == .detachAttach ? nicID : nil)
        try await ip.save(on: app.db)
        let ipID = try ip.requireID()
        let startGeneration = network.generation
        let ipPath = "/api/floating-ips/\(ipID)"

        @Sendable func first() async throws -> HTTPStatus {
            if race == .detachAttach {
                return try await status(app: app, token: token, method: .POST, path: ipPath + "/detach")
            }
            return try await status(
                app: app, token: token, method: .POST, path: ipPath + "/attach",
                body: ["vmId": vmID.uuidString, "interfaceId": nicID.uuidString])
        }

        @Sendable func second() async throws -> HTTPStatus {
            switch race {
            case .attachRelease:
                return try await status(app: app, token: token, method: .DELETE, path: ipPath)
            case .differentAttachTargets, .detachAttach:
                return try await status(
                    app: app, token: token, method: .POST, path: ipPath + "/attach",
                    body: ["loadBalancerId": lbID.uuidString])
            case .sameAttachTarget:
                return try await first()
            case .attachDisableEgress:
                // The body is a boolean, not a string.
                var status = HTTPStatus.internalServerError
                try await app.test(.PUT, "/api/networks/\(networkID)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(["externalAccess": false])
                } afterResponse: { res in
                    status = res.status
                }
                return status
            }
        }

        let (tasks, reachedAdmission) = try await app.db.transaction { held in
            try await QuotaEnforcementService.lockProjectNetworkMutations(projectID: projectID, on: held)
            let tasks = [Task { try await first() }, Task { try await second() }]
            let reached = try await waitForWaiters(2, projectID: projectID, on: app.db)
            return (tasks, reached)
        }
        // Await both handlers even if the lock assertion failed so they cannot
        // outlive the disposable fixture database.
        let results = await [tasks[0].result, tasks[1].result]
        #expect(reachedAdmission, "Both API mutations must join project admission")
        let firstStatus = try results[0].get()
        let secondStatus = try results[1].get()

        let stored = try await FloatingIP.find(ipID, on: app.db)
        let storedNetwork = try #require(try await LogicalNetwork.find(networkID, on: app.db))
        switch race {
        case .attachRelease:
            if firstStatus == .ok {
                #expect(secondStatus == .conflict)
                #expect(stored?.$interface.id == nicID)
                #expect(storedNetwork.generation == startGeneration + 1)
            } else {
                #expect(firstStatus == .notFound)
                #expect(secondStatus == .noContent)
                #expect(stored == nil)
                #expect(storedNetwork.generation == startGeneration)
            }
        case .differentAttachTargets:
            #expect([firstStatus, secondStatus].filter { $0 == .ok }.count == 1)
            #expect([firstStatus, secondStatus].filter { $0 == .conflict }.count == 1)
            let current = try #require(stored)
            #expect(current.$interface.id == (firstStatus == .ok ? nicID : nil))
            #expect(current.$loadBalancer.id == (secondStatus == .ok ? lbID : nil))
            #expect(storedNetwork.generation == startGeneration + 1)
        case .sameAttachTarget:
            #expect(firstStatus == .ok)
            #expect(secondStatus == .ok)
            #expect(stored?.$interface.id == nicID)
            #expect(storedNetwork.generation == startGeneration + 1)
        case .detachAttach:
            #expect(firstStatus == .ok)
            #expect(secondStatus == .ok || secondStatus == .conflict)
            #expect(stored?.$interface.id == nil)
            #expect(stored?.$loadBalancer.id == (secondStatus == .ok ? lbID : nil))
            #expect(storedNetwork.generation == startGeneration + (secondStatus == .ok ? 2 : 1))
        case .attachDisableEgress:
            #expect([firstStatus, secondStatus].filter { $0 == .ok }.count == 1)
            #expect([firstStatus, secondStatus].filter { $0 == .conflict }.count == 1)
            #expect(storedNetwork.externalAccess == (firstStatus == .ok))
            #expect(stored?.$interface.id == (firstStatus == .ok ? nicID : nil))
            #expect(storedNetwork.generation == startGeneration + 1)
        }
    }
}
