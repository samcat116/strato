import Fluent
import StratoShared
import Vapor
import VaporTesting
import AppTestSupport
@testable import App
import Testing

@Suite("Agent Controller Tests", .serialized, .postgresFixture)
struct AgentControllerTests {

    @Test(
        "sanitizedHost keeps only the host and its port",
        arguments: [
            ("cp.example.com", "cp.example.com"), ("localhost:8080", "localhost:8080"),
            ("https://cp.example.com", "cp.example.com"), ("https://cp.example.com/", "cp.example.com"),
            ("cp.example.com/strato", "cp.example.com"), (" cp.example.com \n", "cp.example.com"),
        ])
    func sanitizedHost(raw: String, host: String) {
        #expect(AgentController.sanitizedHost(raw) == host)
    }

    @Test("Agent GET endpoints derive heartbeat status without persisting it")
    func readsDoNotPersistHeartbeatStatus() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "agent-reader",
                email: "agent-reader@example.com",
                displayName: "Agent Reader",
                isSystemAdmin: true)
            let token = try await admin.generateAPIKey(on: app.db)
            let organization = try await builder.createOrganization(name: "Agent Read Org")

            let freshOffline = try await makeAgent(
                name: "fresh-offline",
                status: .offline,
                lastHeartbeat: Date(),
                organization: organization,
                on: app.db)
            let staleOnline = try await makeAgent(
                name: "stale-online",
                status: .online,
                lastHeartbeat: Date().addingTimeInterval(-120),
                organization: organization,
                on: app.db)

            try await app.test(.GET, "/api/agents") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let responses = try res.content.decode(PagedResponse<AgentResponse>.self).items
                let statusByID = Dictionary(uniqueKeysWithValues: responses.map { ($0.id, $0.status) })
                #expect(statusByID[freshOffline.id!] == .online)
                #expect(statusByID[staleOnline.id!] == .offline)
            }

            try await app.test(.GET, "/api/agents/\(freshOffline.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let response = try res.content.decode(AgentResponse.self)
                #expect(response.status == .online)
            }

            let persistedFresh = try #require(try await Agent.find(freshOffline.id, on: app.db))
            let persistedStale = try #require(try await Agent.find(staleOnline.id, on: app.db))
            #expect(persistedFresh.status == .offline)
            #expect(persistedStale.status == .online)
        }
    }

    @Test(
        "Heartbeat status is measured on the cluster clock, and a legacy future heartbeat is not online",
        arguments: [
            (-1, .offline, .online), (120, .online, .offline),
        ] as [(TimeInterval, AgentStatus, AgentStatus)])
    func heartbeatStatusUsesClusterClock(sinceNow offset: TimeInterval, stored: AgentStatus, derived: AgentStatus) {
        let instant = ClusterInstant.testing(Date(timeIntervalSince1970: 1_000))
        let agent = Agent(
            name: "clock-agent", hostname: "clock-agent.example", version: "1.0.0", siteID: UUID(), status: stored,
            resources: AgentResources(
                totalCPU: 8, availableCPU: 8, totalMemory: 1024, availableMemory: 1024, totalDisk: 1024,
                availableDisk: 1024),
            lastHeartbeat: instant.date.addingTimeInterval(offset))

        #expect(agent.isOnline(at: instant) == (derived == .online))
        #expect(agent.statusBasedOnHeartbeat(at: instant) == derived)
    }

    private func makeAgent(
        name: String,
        status: AgentStatus,
        lastHeartbeat: Date,
        organization: Organization,
        on db: Database
    ) async throws -> Agent {
        try await TestDataBuilder(db: db).createAgent(
            named: name,
            hostname: "\(name).example",
            version: "1.0.0",
            status: status,
            resources: AgentResources(
                totalCPU: 8,
                availableCPU: 8,
                totalMemory: 16_000_000_000,
                availableMemory: 16_000_000_000,
                totalDisk: 100_000_000_000,
                availableDisk: 100_000_000_000),
            lastHeartbeat: lastHeartbeat,
            organizationScope: .organization(try organization.requireID()))
    }
}
