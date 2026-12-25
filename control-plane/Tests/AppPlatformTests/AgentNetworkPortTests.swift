import AppTestSupport
import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("The network ports that an agent reports", .serialized, .postgresFixture)
struct AgentNetworkPortTests {
    /// The parts of the API's answer that this suite is about.
    private struct Detail: Content {
        struct Port: Content, Equatable {
            let name: String
            let linkUp: Bool
            let speedMbps: Int64?
            let addresses: [String]?
            let carriesVmUplink: Bool
            let carriesTunnels: Bool
            let carriesDefaultRoute: Bool
        }
        let networkPorts: [Port]?
        let hostAddresses: [String]?
        let uplinkReady: Bool?
    }

    @Test("The API returns what the last heartbeat with ports said")
    func returnsReportedPorts() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "ports-admin", email: "ports@example.com", isSystemAdmin: true)
            _ = try await builder.createOrganization(name: "Ports")
            let token = try await admin.generateAPIKey(on: app.db)
            _ = try await builder.registerAgent(on: app, named: "ports")
            let id = try #require(try await Agent.query(on: app.db).filter(\.$name == "ports").first()).requireID()

            func beat(_ ports: [HostNetworkPort]?) async throws {
                let agent = try #require(try await Agent.find(id, on: app.db))
                try await app.agentService.updateAgentHeartbeat(
                    AgentHeartbeatMessage(
                        agentId: id.uuidString, resources: agent.resources, uplinkReady: true,
                        hostAddresses: ["192.0.2.21/24"], networkPorts: ports),
                    fromAgentKey: agent.identity.key)
            }
            func detail() async throws -> Detail {
                var detail: Detail?
                try await app.test(.GET, "/api/agents/\(id)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { response in
                    #expect(response.status == .ok)
                    detail = try response.content.decode(Detail.self)
                }
                return try #require(detail)
            }

            #expect(try await detail().networkPorts == nil)

            var uplink = HostNetworkPort(name: "enp5s0f0", linkUp: true)
            uplink.speedMbps = 10_000
            uplink.addresses.values = []
            uplink.carriesVmUplink = true
            try await beat([HostNetworkPort(name: "enp3s0", linkUp: false), uplink])

            let expected: [Detail.Port] = [
                .init(
                    name: "enp3s0", linkUp: false, speedMbps: nil, addresses: nil, carriesVmUplink: false,
                    carriesTunnels: false, carriesDefaultRoute: false),
                .init(
                    name: "enp5s0f0", linkUp: true, speedMbps: 10_000, addresses: [], carriesVmUplink: true,
                    carriesTunnels: false, carriesDefaultRoute: false),
            ]
            let reported = try await detail()
            #expect(reported.networkPorts == expected)
            #expect(reported.hostAddresses == ["192.0.2.21/24"])
            #expect(reported.uplinkReady == true)

            // A heartbeat without ports says nothing about them.
            try await beat(nil)
            #expect(try await detail().networkPorts == expected)

            try await beat([])
            #expect(try await detail().networkPorts == [])
        }
    }
}
