import AppTestSupport
import Fluent
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Network and DNS deletion races", .serialized, .postgresFixture)
struct NetworkDeletionRaceTests {
    private func withFixture(
        _ body: (Application, Project, LogicalNetwork, String) async throws -> Void
    ) async throws {
        try await withTestApp(maxConnectionsPerEventLoop: 8) { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(isSystemAdmin: true)
            let org = try await builder.createOrganization()
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = try org.requireID()
            try await user.save(on: app.db)
            let project = try await builder.createProject(
                name: "deletion-admission", description: "race", organization: org)
            let network = try await builder.createNetwork(
                name: "race-net", project: project, subnet: "10.34.0.0/24", gateway: "10.34.0.1",
                externalAccess: false)
            let token = try await user.generateAPIKey(on: app.db)
            try await body(app, project, network, token)
        }
    }

    private func delete(path: String, app: Application, token: String) async throws -> HTTPStatus {
        var status = HTTPStatus.internalServerError
        try await app.test(.DELETE, path) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
        } afterResponse: { response in
            status = response.status
        }
        return status
    }

    @Test("Network deletion and load balancer creation serialize in either order", arguments: [true, false])
    func loadBalancerRace(createFirst: Bool) async throws {
        try await withFixture { app, project, network, token in
            let projectID = try project.requireID()
            let networkID = try network.requireID()

            @Sendable func createBalancer() async throws -> HTTPStatus {
                var status = HTTPStatus.internalServerError
                try await app.test(.POST, "/api/load-balancers") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        CreateLoadBalancerRequest(
                            name: "race-lb", projectId: projectID, logicalNetworkId: networkID,
                            protocol: .tcp, healthCheck: nil))
                } afterResponse: { response in
                    status = response.status
                }
                return status
            }

            @Sendable func deleteNetwork() async throws -> HTTPStatus {
                try await delete(path: "/api/networks/\(networkID)", app: app, token: token)
            }

            let key = AdvisoryLockKey.object(.projectNetwork, id: projectID)
            if createFirst {
                let statuses = try await admissionRace(
                    app: app, key: key, inOrder: true, first: createBalancer, second: deleteNetwork)
                #expect(statuses[0] == .ok)
                #expect(statuses[1] == .conflict)
                #expect(try await LogicalNetwork.find(networkID, on: app.db) != nil)
            } else {
                let statuses = try await admissionRace(
                    app: app, key: key, inOrder: true, first: deleteNetwork, second: createBalancer)
                #expect(statuses[0] == .noContent)
                #expect(statuses[1] == .notFound)
                #expect(try await LogicalNetwork.find(networkID, on: app.db) == nil)
            }
            #expect(
                try await LoadBalancer.query(on: app.db).filter(\.$logicalNetwork.$id == networkID).count()
                    == (createFirst ? 1 : 0))
        }
    }

    @Test("Network deletion counts a newly committed interface after waiting")
    func newlyAttachedInterface() async throws {
        try await withFixture { app, project, network, token in
            let projectID = try project.requireID()
            let networkID = try network.requireID()
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "race-vm", project: project)
            let vmID = try vm.requireID()
            let key = AdvisoryLockKey.object(.projectNetwork, id: projectID)

            let (deletion, waiting) = try await app.db.transaction { held in
                try await AdvisoryLock.acquireTransactionLock(key, on: held)
                let deletion = Task {
                    try await delete(path: "/api/networks/\(networkID)", app: app, token: token)
                }
                let waiting = await waitForWaiters(1, key: key, on: app.db)
                // NIC insertion doesn't require the project admission lock.
                // The fixture commits a NIC after the delete's request-level
                // read; the API must still return the friendly count conflict.
                try await VMNetworkInterface(
                    vmID: vmID, logicalNetworkID: networkID,
                    macAddress: MACAllocator.generateCandidate().description
                ).save(on: held)
                return (deletion, waiting)
            }
            #expect(try await deletion.value == .conflict)
            #expect(waiting)
            #expect(try await LogicalNetwork.find(networkID, on: app.db) != nil)
            #expect(
                try await VMNetworkInterface.query(on: app.db).filter(\.$logicalNetwork.$id == networkID).count() == 1)
        }
    }

    @Test("DNS zone deletion and primary attachment serialize in either order", arguments: [true, false])
    func dnsZoneRace(attachFirst: Bool) async throws {
        try await withFixture { app, project, network, token in
            let zone = DNSZone(name: "race.internal", projectID: try project.requireID())
            try await zone.save(on: app.db)
            let zoneID = try zone.requireID()
            let networkID = try network.requireID()
            let startGeneration = network.generation

            @Sendable func attachZone() async throws -> HTTPStatus {
                var status = HTTPStatus.internalServerError
                try await app.test(.POST, "/api/dns-zones/\(zoneID)/networks") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(AttachDNSZoneRequest(networkId: networkID, primary: true))
                } afterResponse: { response in
                    status = response.status
                }
                return status
            }

            @Sendable func deleteZone() async throws -> HTTPStatus {
                try await delete(path: "/api/dns-zones/\(zoneID)", app: app, token: token)
            }

            let key = AdvisoryLockKey.object(.dnsZone, id: zoneID)
            if attachFirst {
                let statuses = try await admissionRace(
                    app: app, key: key, inOrder: true, first: attachZone, second: deleteZone)
                #expect(statuses[0] == .ok)
                #expect(statuses[1] == .conflict)
                #expect(try await DNSZone.find(zoneID, on: app.db) != nil)
            } else {
                let statuses = try await admissionRace(
                    app: app, key: key, inOrder: true, first: deleteZone, second: attachZone)
                #expect(statuses[0] == .noContent)
                #expect(statuses[1] == .notFound)
                #expect(try await DNSZone.find(zoneID, on: app.db) == nil)
            }
            let storedNetwork = try #require(try await LogicalNetwork.find(networkID, on: app.db))
            #expect(storedNetwork.$primaryDNSZone.id == (attachFirst ? zoneID : nil))
            #expect(storedNetwork.domainName == (attachFirst ? "race.internal" : nil))
            #expect(storedNetwork.generation == startGeneration + (attachFirst ? 1 : 0))
            #expect(
                try await DNSZoneNetwork.query(on: app.db).filter(\.$zone.$id == zoneID).count()
                    == (attachFirst ? 1 : 0))
        }
    }
}
