import AppTestSupport
import Fluent
import Foundation
import StratoShared
import Testing
import Vapor

@testable import App

@Suite("Desired load balancers", .serialized, .postgresFixture)
struct DesiredLoadBalancerTests {
    private struct Lab {
        let app: Application
        let builder: TestDataBuilder
        let project: Project
        let siteID: UUID

        func network(_ name: String, octet: Int) async throws -> UUID {
            let network = LogicalNetwork(
                name: name, subnet: "10.\(octet).0.0/16", gateway: "10.\(octet).0.1",
                projectID: try project.requireID(), siteID: siteID)
            try await network.save(on: app.db)
            return try network.requireID()
        }

        func loadBalancer(_ name: String, vip: String, on networkID: UUID) async throws -> UUID {
            let loadBalancer = LoadBalancer(
                name: name, projectID: try project.requireID(), logicalNetworkID: networkID, vip: vip,
                protocolName: .tcp)
            try await loadBalancer.save(on: app.db)
            return try loadBalancer.requireID()
        }

        @discardableResult
        func nicBackend(
            of loadBalancerID: UUID, on networkID: UUID, address: String?, detaching: Bool = false
        ) async throws -> (backendID: UUID, vmID: UUID) {
            let vm = try await builder.createVM(name: "vm-\(UUID().uuidString.prefix(8))", project: project)
            let nic = VMNetworkInterface(
                vmID: try vm.requireID(), logicalNetworkID: networkID,
                macAddress: MACAllocator.generateCandidate().description)
            nic.detachGeneration = detaching ? 2 : nil
            try await nic.save(on: app.db)
            if let address {
                try await VMInterfaceAddress(
                    interfaceID: try nic.requireID(), logicalNetworkID: networkID, family: .ipv4, address: address,
                    prefixLength: 16
                ).save(on: app.db)
            }
            let backend = LoadBalancerBackend(loadBalancerID: loadBalancerID, interfaceID: try nic.requireID())
            try await backend.save(on: app.db)
            return (try backend.requireID(), try vm.requireID())
        }
    }

    private func withLab(_ test: (Lab) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Balanced Org")
            let project = try await builder.createProject(
                name: "Balanced", description: "load balancers", organization: organization)
            let site = Site(name: "balanced", organizationScope: .organization(try organization.requireID()))
            try await site.save(on: app.db)
            try await test(Lab(app: app, builder: builder, project: project, siteID: try site.requireID()))
        }
    }

    @Test("Each load balancer gets its own listeners and reachable backends, in a stable order")
    func assemblesChildren() async throws {
        try await withLab { lab in
            let front = try await lab.network("front", octet: 10), back = try await lab.network("back", octet: 20)
            let web = try await lab.loadBalancer("web", vip: "10.10.0.10", on: front)
            let empty = try await lab.loadBalancer("empty", vip: "10.10.0.11", on: front)
            let other = try await lab.loadBalancer("other", vip: "10.20.0.10", on: back)
            for port in [443, 80] {
                try await LoadBalancerListener(loadBalancerID: web, port: port, backendPort: 8000 + port)
                    .save(on: lab.app.db)
            }
            try await LoadBalancerListener(loadBalancerID: other, port: 53, backendPort: 53).save(on: lab.app.db)
            // The VM's own network decides where health checks come from.
            let nic = try await lab.nicBackend(of: web, on: back, address: "10.20.0.30")
            try await lab.nicBackend(of: web, on: back, address: "10.20.0.31", detaching: true)
            try await lab.nicBackend(of: web, on: back, address: nil)
            let external = LoadBalancerBackend(loadBalancerID: web, address: "192.0.2.7")
            try await external.save(on: lab.app.db)

            let desired = try await lab.app.desiredStateAssembler.desiredLoadBalancers(
                networkIDs: [front, back], on: lab.app.db)
            let inFront = try #require(desired[front])
            #expect(inFront.map(\.id) == [web, empty].map(\.uuidString).sorted())
            let balancer = try #require(inFront.first { $0.id == web.uuidString })
            #expect(balancer.listeners.values.map(\.port) == [80, 443])
            #expect(balancer.listeners.values.map(\.backendPort) == [8080, 8443])
            let expected = [
                DesiredLoadBalancerBackend(
                    id: nic.backendID, ipAddress: "10.20.0.30", vmId: nic.vmID, nicIndex: 0, networkId: back,
                    healthCheckSourceIP: "10.20.0.1"),
                DesiredLoadBalancerBackend(id: try external.requireID(), ipAddress: "192.0.2.7"),
            ]
            #expect(balancer.backends.values == expected.sorted { $0.id < $1.id })
            let without = try #require(inFront.first { $0.id == empty.uuidString })
            #expect(without.listeners.values.isEmpty && without.backends.values.isEmpty)
            #expect(desired[back]?.map(\.id) == [other.uuidString])

            let onlyBack = try await lab.app.desiredStateAssembler.desiredLoadBalancers(
                networkIDs: [back], on: lab.app.db)
            #expect(onlyBack.keys.sorted { $0.uuidString < $1.uuidString } == [back])
        }
    }

    @Test("100 load balancers take as many queries as one")
    func queryCountDoesNotGrow() async throws {
        try await withLab { lab in
            let networkID = try await lab.network("busy", octet: 10)
            func add(_ range: Range<Int>) async throws {
                for index in range {
                    let id = try await lab.loadBalancer("lb-\(index)", vip: "10.10.1.\(index + 1)", on: networkID)
                    try await LoadBalancerListener(loadBalancerID: id, port: 80, backendPort: 80).save(on: lab.app.db)
                    for backend in 0..<2 {
                        try await lab.nicBackend(
                            of: id, on: networkID, address: "10.10.\(2 + backend).\(index + 1)")
                    }
                }
            }
            func queries(expecting count: Int) async throws -> Int {
                let history = QueryHistory()
                let db = try #require(
                    lab.app.databases.database(
                        .psql, logger: lab.app.logger, on: lab.app.eventLoopGroup.next(), history: history))
                let desired = try await lab.app.desiredStateAssembler.desiredLoadBalancers(
                    networkIDs: [networkID], on: db)
                #expect(desired[networkID]?.count == count)
                #expect(desired[networkID]?.allSatisfy { $0.backends.values.count == 2 } == true)
                return history.queries.count
            }
            try await add(0..<1)
            let one = try await queries(expecting: 1)
            try await add(1..<100)
            #expect(try await queries(expecting: 100) == one)
        }
    }
}
