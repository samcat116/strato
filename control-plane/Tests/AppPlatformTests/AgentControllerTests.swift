import Fluent
import SQLKit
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

    @Test("Agent cursor crosses a hidden batch, and counts, capacity and names exclude hidden hosts")
    func agentCursorAndOverview() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "agent-pages", email: "agent-pages@example.com", isSystemAdmin: false)
            let org = try await builder.createOrganization(name: "Readable")
            let other = try await builder.createOrganization(name: "Hidden")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            let token = try await user.generateAPIKey(on: app.db)
            let visible = try await makeAgent(
                name: "survivor", status: .online, lastHeartbeat: Date(), organization: org, on: app.db)
            let visibleID = try visible.requireID()
            let hiddenScope = OrganizationScope.organization(try other.requireID())
            let site = try await builder.createSite(name: "Other site", organizationScope: hiddenScope)
            let siteID = try site.requireID()
            let hidden = (0..<ListPaging.cursorScanBudget(limit: 25)).map { index in
                let agent = Agent(
                    name: "hidden-\(index)", hostname: "secret", version: "1", siteID: siteID,
                    status: .online, resources: visible.resources, lastHeartbeat: Date())
                agent.organizationScope = hiddenScope
                return agent
            }
            try await hidden.create(on: app.db)
            let hiddenID = try hidden[0].requireID()
            try await Agent.query(on: app.db).filter(\.$id == visibleID)
                .set(\.$createdAt, to: Date(timeIntervalSince1970: 100)).update()

            let response = try await app.sendRequest(.GET, "/api/agents?cursor=&limit=25") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            }
            #expect(response.status == .ok)
            let first = try response.content.decode(AgentListPage.self)
            #expect(first.items.isEmpty)
            #expect(first.total == nil)
            #expect(first.offset == nil)
            let cursor = try #require(first.nextCursor)
            #expect(!cursor.contains(hiddenID.uuidString.lowercased()))
            try await app.test(.GET, "/api/agents?cursor=\(cursor)&limit=25") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let page = try res.content.decode(AgentListPage.self)
                #expect(page.items.map(\.id) == [visibleID])
                #expect(page.nextCursor == nil)
            }
            try await app.test(.GET, "/api/agents?offset=1&limit=1") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                let page = try res.content.decode(PagedResponse<AgentResponse>.self)
                #expect(page.total == 1)
                #expect(page.items.isEmpty)
            }
            try await app.test(.GET, "/api/agents/reports/overview?hosts=\(hiddenID)%7C\(visibleID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let overview = try res.content.decode(AgentOverview.self)
                #expect(overview.total == 1)
                #expect(overview.online == 1)
                #expect(overview.capacity.totalCpu == 8)
                #expect(overview.statusCounts == ["online": 1])
                #expect(overview.sample.map(\.id) == [visibleID])
                #expect(overview.busiest.map(\.id) == [visibleID])
                #expect(overview.names == [visibleID.uuidString.lowercased(): "survivor"])
            }
        }
    }

    @Test("Agent cursor orders timestamp ties, preserves filters and stops at the last match")
    func agentPageBoundaries() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "agent-boundary", email: "agent-boundary@example.com", isSystemAdmin: true)
            let token = try await admin.generateAPIKey(on: app.db)
            let org = try await builder.createOrganization(name: "East")
            let other = try await builder.createOrganization(name: "West")
            var expected: [UUID] = []
            for index in 0..<4 {
                let agent = try await makeAgent(
                    name: "edge-\(index)", status: .offline, lastHeartbeat: .distantPast,
                    organization: index == 3 ? other : org, on: app.db)
                let id = try agent.requireID()
                if index < 2 { expected.append(id) }
                try await Agent.query(on: app.db).filter(\.$id == id)
                    .set(\.$createdAt, to: Date(timeIntervalSince1970: 100))
                    .set(\.$labels, to: ["zone": index == 2 ? "b" : "a"]).update()
            }
            expected.sort { $0.uuidString > $1.uuidString }
            let orgID = try org.requireID()
            let query = "organization_id=\(orgID)&filter=label:zone=a&q=EDGE&limit=1&cursor="
            var cursor = ""
            for index in 0...1 {
                let response = try await app.sendRequest(.GET, "/api/agents?\(query)\(cursor)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                }
                #expect(response.status == .ok)
                let page = try response.content.decode(AgentListPage.self)
                #expect(page.items.map(\.id) == [expected[index]])
                if index == 0 {
                    cursor = try #require(page.nextCursor)
                } else {
                    #expect(page.nextCursor == nil)
                }
            }
            let denied = try await app.sendRequest(.GET, "/api/agents/reports/overview")
            #expect(denied.status == .unauthorized)
            try await app.test(.GET, "/api/agents?cursor=broken") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("An unrepresentable online capacity sum fails the overview without trapping")
    func overviewCapacityRange() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "capacity", email: "capacity@example.com", isSystemAdmin: true)
            let token = try await admin.generateAPIKey(on: app.db)
            let org = try await builder.createOrganization(name: "Large fleet")
            for index in 0..<2 {
                let agent = try await makeAgent(
                    name: "storage-\(index)", status: .online, lastHeartbeat: Date(), organization: org, on: app.db)
                agent.totalDisk = Int64.max / 2 + 1
                try await agent.save(on: app.db)
            }
            let response = try await app.sendRequest(.GET, "/api/agents/reports/overview") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            }
            #expect(response.status == .internalServerError)
            #expect(response.body.string.contains("Fleet capacity exceeds the supported range"))
        }
    }

    @Test("Heartbeats refreshed during list and overview reads stay online")
    func heartbeatDuringAgentFetch() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "reader", email: "reader@example.com", isSystemAdmin: true)
            let token = try await admin.generateAPIKey(on: app.db)
            let org = try await builder.createOrganization(name: "Heartbeat")
            let agent = try await makeAgent(
                name: "node", status: .offline, lastHeartbeat: .distantPast, organization: org, on: app.db)
            let id = try agent.requireID()

            // In this disposable fixture, every SELECT sees a heartbeat at
            // the start of that statement, newer than any prior clock read.
            // This exercises both the candidate scan and separate detail load.
            let sql = try app.db.requireSQL()
            try await sql.raw("ALTER TABLE agents RENAME TO heartbeat_agents").run()
            try await sql.raw("ALTER TABLE heartbeat_agents RENAME COLUMN last_heartbeat TO stored_heartbeat").run()
            try await sql.raw(
                "CREATE VIEW agents AS SELECT *, statement_timestamp() AS last_heartbeat FROM heartbeat_agents"
            ).run()

            for path in ["/api/agents?cursor=&q=online", "/api/agents?limit=1"] {
                let response = try await app.sendRequest(.GET, path) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                }
                #expect(response.status == .ok)
                let page = try response.content.decode(AgentListPage.self)
                #expect(page.items.map(\.id) == [id])
                #expect(page.items.first?.isOnline == true)
                #expect(page.items.first?.status == .online)
            }
            let response = try await app.sendRequest(.GET, "/api/agents/reports/overview") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            }
            #expect(response.status == .ok)
            let overview = try response.content.decode(AgentOverview.self)
            #expect(overview.online == 1)
            #expect(overview.statusCounts == ["online": 1])
            #expect(overview.capacity.totalCpu == 8)
            #expect(overview.busiest.map(\.id) == [id])
        }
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
