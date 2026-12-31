import AppTestSupport
import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("How an agent's host compares with a new one", .serialized, .postgresFixture)
struct AgentHostSetupTests {
    private struct Detail: Content { let hostSetup: HostSetupReport? }

    @Test("The API returns the last report until the agent's version changes")
    func returnsReport() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "setup-admin", email: "setup@example.com", isSystemAdmin: true)
            _ = try await builder.createOrganization(name: "Setup")
            let token = try await admin.generateAPIKey(on: app.db)
            _ = try await builder.registerAgent(on: app, named: "setup")
            let id = try #require(try await Agent.query(on: app.db).filter(\.$name == "setup").first()).requireID()

            func beat(_ report: HostSetupReport?) async throws {
                let agent = try #require(try await Agent.find(id, on: app.db))
                try await app.agentService.updateAgentHeartbeat(
                    AgentHeartbeatMessage(agentId: id.uuidString, resources: agent.resources, hostSetup: report),
                    fromAgentKey: agent.identity.key)
            }
            func reported() async throws -> HostSetupReport? {
                var detail: Detail?
                try await app.test(.GET, "/api/agents/\(id)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { response in
                    #expect(response.status == .ok)
                    detail = try response.content.decode(Detail.self)
                }
                return try #require(detail).hostSetup
            }

            #expect(try await reported() == nil)
            let behind = HostSetupReport(
                mode: "managed", appliedVersion: "v0.1.6",
                changes: [
                    HostSetupChange(id: "coredns", summary: "Update CoreDNS from 1.11.1 to 1.12.0."),
                    HostSetupChange(
                        id: "packages", summary: "Install the package: swtpm.", interrupts: "Services can restart.",
                        needsOperator: true),
                    HostSetupChange(
                        id: "frr-update", summary: "Install a security update of FRR.", needsOperator: true,
                        updatesPackages: true, fixesSecurity: true),
                ],
                recentChanges: [
                    HostSetupPastChange(
                        id: "alloy", summary: "Install Alloy.", at: Date(timeIntervalSince1970: 1_798_600_000),
                        version: "v0.1.6",
                        automatic: true)
                ],
                makesChanges: true, packagesCheckedAt: Date(timeIntervalSince1970: 1_798_700_000))
            try await beat(behind)
            #expect(try await reported() == behind)

            // An agent that has just started hasn't looked yet.
            try await beat(nil)
            #expect(try await reported() == behind)
            _ = try await builder.registerAgent(on: app, named: "setup")
            #expect(try await reported() == behind)

            // Another version has another list to compare with.
            _ = try await builder.registerAgent(on: app, named: "setup", version: "1.1.0")
            #expect(try await reported() == nil)

            try await beat(HostSetupReport(mode: "managed", appliedVersion: "v0.1.7"))
            #expect(try await reported()?.changes.isEmpty == true)
        }
    }
}
