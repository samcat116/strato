import Fluent
import Foundation
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("Private object storage on networks", .serialized, .postgresFixture)
struct PrivateObjectStorageTests {
    private func setHost(_ space: ObjectStorageSpace, resolver: Bool = true, _ capabilities: [String]) async throws {
        let db = space.fixture.app.db
        let agent = try #require(try await Agent.find(space.agent, on: db))
        agent.resolverCapable = resolver
        agent.networkCapability = NetworkCapability.overlay.protocolValue
        let now = Date()
        agent.dependencyObservations = [
            NodeDependencyObservation(
                id: .ovnOvs, role: .networking, desiredState: .required, ownership: .observeOnly,
                supervisorState: .active, compatibility: .compatible, functionalState: .healthy, checkedAt: now,
                lastHealthyAt: now, affectedCapabilities: [.overlayNetworking, .networkResolver])
        ]
        agent.dependencyObservationsReceivedAt = now
        try await agent.save(on: db)
        let sql = try #require(db as? any SQLDatabase)
        let offered = #"["\#(capabilities.joined(separator: #"",""#))"]"#
        try await sql.raw(
            "UPDATE agents SET protocol_capabilities = \(bind: offered)::json WHERE id = \(bind: space.agent)"
        ).run()
        // Without one, a site takes no networks.
        try await sql.raw("UPDATE sites SET network_controller_agent_id = \(bind: space.agent)").run()
    }

    private func decoded(_ response: TestingHTTPResponse) throws -> NetworkResponse {
        #expect(response.status == .ok, "\(response.body.string)")
        return try response.content.decode(NetworkResponse.self)
    }

    private func create(_ name: String, _ more: String, in space: ObjectStorageSpace) async throws -> NetworkResponse {
        let (project, site) = (try space.fixture.project.requireID(), try space.fixture.site.requireID())
        let subnet = "10.\(50 + name.count).0.0/24"
        return try decoded(
            try await space.send(
                .POST, "/api/networks",
                #"{"name":"\#(name)","projectId":"\#(project)","siteId":"\#(site)","subnet":"\#(subnet)"\#(more)}"#))
    }

    /// Puts a VM on the agent's host into `networks`.
    private func attach(_ networks: [UUID], in space: ObjectStorageSpace) async throws {
        let db = space.fixture.app.db
        let vm = try await space.fixture.builder.createVM(name: "web", project: space.fixture.project)
        vm.hypervisorId = space.agent.uuidString
        try await vm.save(on: db)
        try await attachBootVolume(to: vm, on: space.agent.uuidString, using: db)
        for (index, network) in networks.enumerated() {
            try await VMNetworkInterface(
                vmID: try vm.requireID(), logicalNetworkID: network, macAddress: "52:54:00:00:00:0\(index)",
                deviceName: "net\(index)", orderIndex: index
            ).save(on: db)
        }
    }

    private func desired(_ space: ObjectStorageSpace) async throws -> DesiredPrivateObjectStorage? {
        try await DesiredStateAssembler(app: space.fixture.app).assemble(agentId: space.agent.uuidString)
            .optionalPrivateObjectStorage
    }

    private static let capabilities = [
        AgentProtocolCompatibility.objectStorage, AgentProtocolCompatibility.privateObjectStorage,
    ]

    @Test("A network without IPv4 is told that private object storage needs it, and hosts don't set it up")
    func ipv6OnlyNetwork() async throws {
        try await withObjectStorageSpace { space in
            try await setHost(space, Self.capabilities + [AgentProtocolCompatibility.ipv6OnlyNetworks])
            let (project, site) = (try space.fixture.project.requireID(), try space.fixture.site.requireID())
            let network = try decoded(
                try await space.send(
                    .POST, "/api/networks",
                    #"{"name":"six","projectId":"\#(project)","siteId":"\#(site)","privateObjectStorage":true}"#))
            #expect(network.privateObjectStorageWarning?.contains("IPv4") == true)
            let networkID = try #require(network.id)
            try await attach([networkID], in: space)
            #expect(try await desired(space) == nil)

            // Guests from before the IPv4 subnet would lose the gateway's own
            // IPv6 address, so it waits until all have an IPv4 address.
            let dual = try decoded(
                try await space.send(.PUT, "/api/networks/\(networkID)", #"{"subnet":"10.77.0.0/24"}"#))
            #expect(dual.privateObjectStorageWarning?.contains("no IPv4 address") == true)
            #expect(try await desired(space) == nil)

            let db = space.fixture.app.db
            let nic = try #require(
                try await VMNetworkInterface.query(on: db).filter(\.$logicalNetwork.$id == networkID).first())
            try await VMInterfaceAddress(
                interfaceID: nic.requireID(), logicalNetworkID: networkID, family: .ipv4, address: "10.77.0.10",
                prefixLength: 24, gateway: "10.77.0.1"
            ).save(on: db)
            #expect(try await desired(space)?.networkIds.values == [networkID.uuidString])
        }
    }

    @Test("A host learns of the gateway for its guests' networks that asked for it")
    func desiredState() async throws {
        try await withObjectStorageSpace { space in
            try await setHost(space, Self.capabilities)
            let plain = try await create("a", "", in: space)
            let wanted = try await create("bb", #","privateObjectStorage":true,"externalAccess":false"#, in: space)
            #expect(!plain.privateObjectStorage && wanted.privateObjectStorage)
            #expect(wanted.privateObjectStorageWarning == nil)

            let (plainID, wantedID) = (try #require(plain.id), try #require(wanted.id))
            try await attach([plainID, wantedID], in: space)
            let told = try #require(try await desired(space))
            #expect(told.endpoint == "https://s3.example.com")
            #expect(told.networkIds.values == [wantedID.uuidString])

            let on = try decoded(
                try await space.send(.PUT, "/api/networks/\(plainID)", #"{"privateObjectStorage":true}"#))
            #expect(on.privateObjectStorage)
            #expect(try await desired(space)?.networkIds.values.count == 2)
            for id in [plainID, wantedID] {
                _ = try decoded(
                    try await space.send(.PUT, "/api/networks/\(id)", #"{"privateObjectStorage":false}"#))
            }
            #expect(try await desired(space) == nil)
        }
    }

    @Test("A network says why its guests get no private object storage")
    func warnings() async throws {
        try await withObjectStorageSpace { space in
            let app = space.fixture.app
            try await setHost(space, [AgentProtocolCompatibility.objectStorage])
            let id = try #require(try await create("a", #","privateObjectStorage":true"#, in: space).id)
            try await attach([id], in: space)
            func warning(after change: String = "{}") async throws -> String {
                _ = try decoded(try await space.send(.PUT, "/api/networks/\(id)", change))
                let network = try decoded(try await space.send(.GET, "/api/networks/\(id)"))
                return try #require(network.privateObjectStorageWarning)
            }

            #expect(try await warning().contains("until the agent there is updated"))
            #expect(try await warning(after: #"{"resolverEnabled":false}"#).contains("resolver, which is off"))
            #expect(try await desired(space) == nil)
            _ = try decoded(try await space.send(.PUT, "/api/networks/\(id)", #"{"resolverEnabled":true}"#))

            try await setHost(space, resolver: false, Self.capabilities)
            #expect(try await warning().contains("Install CoreDNS"))
            #expect(try await desired(space) == nil)

            try await setHost(space, Self.capabilities)
            #expect(try await desired(space) != nil)
            let gateway = try #require(try await ObjectStorageGateway.query(on: app.db).first())
            gateway.endpoint = "https://192.0.2.10:8443"
            try await gateway.save(on: app.db)
            #expect(try await warning().contains("DNS name"))
            #expect(try await desired(space) == nil, "guests find the way by the gateway's name")
        }
    }

    @Test(
        "Only an endpoint with a name can have a private way, also one that ends with the root's dot",
        arguments: [
            ("https://s3.example.com", true), ("https://s3.example.com.:7480", true), ("https://192.0.2.10", false),
            ("https://[fd00::1]:7480", false), ("https://.", false),
        ])
    func names(endpoint: String, isName: Bool) {
        #expect(PrivateObjectStorage.hasName(endpoint) == isName)
    }
}
