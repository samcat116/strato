import AppTestSupport
import Fluent
import SQLKit
import Testing
import Vapor

@testable import App

/// `update-check` (#2135): what the new version says about an installation
/// before it replaces the old one.
@Suite("Update Check Command", .serialized, .postgresFixture)
struct UpdateCheckCommandTests {
    private func agent(
        _ name: String, protocolMajor: Int?, version: String = "v0.1.6", status: String = "online",
        desired: String? = nil
    ) -> UpdateCheck.Agent {
        .init(
            name: name, version: version, status: status, protocolMajor: protocolMajor, desiredVersion: desired)
    }

    private func run(_ app: Application) async throws -> (lines: [String], blocked: Bool) {
        let input = CommandInput(arguments: [UpdateCheckCommand.name])
        let console = CaptureConsole()
        var context = CommandContext(console: console, input: input)
        context.application = app
        do {
            try await UpdateCheckCommand().run(using: context, signature: .init())
            return (console.lines, false)
        } catch is UpdateCheckCommand.Blocked {
            return (console.lines, true)
        }
    }

    @Test("An agent of another protocol is left behind, whether or not it is online")
    func namesAgentsLeftBehind() {
        let check = UpdateCheck(
            agents: [
                agent("a", protocolMajor: 1), agent("b", protocolMajor: 2),
                agent("c", protocolMajor: 1, status: "offline"),
                agent("d", protocolMajor: 0, version: "v0.1.2"),
            ], version: "v0.2.0", protocolMajor: 2)

        #expect(check.ready.map(\.name) == ["b"])
        #expect(check.leftBehind.map(\.name) == ["a", "c", "d"])
        #expect(
            check.report(version: "v0.2.0", protocolMajor: 2) == [
                "3 of 4 agent(s) can't work with v0.2.0:",
                "  a (v0.1.6, online) speaks protocol 1, and v0.2.0 needs protocol 2",
                "  c (v0.1.6, offline) speaks protocol 1, and v0.2.0 needs protocol 2",
                "  d (v0.1.2, online) speaks a protocol from before version 1, and v0.2.0 needs protocol 2",
            ])
    }

    @Test("An agent that already has the new version assigned updates itself")
    func stagedAgentsAreNotLeftBehind() {
        let check = UpdateCheck(
            agents: [
                agent("staged", protocolMajor: 1, desired: "0.2.0"),
                agent("other", protocolMajor: 1, desired: "v0.1.7"),
            ], version: "v0.2.0", protocolMajor: 2)

        #expect(check.updatesItself.map(\.name) == ["staged"])
        #expect(check.leftBehind.map(\.name) == ["other"])
    }

    @Test("Agents that work with this version pass, and one never seen since stays a note")
    func passesWithCurrentAgents() async throws {
        try await withProjectApp(prefix: "update-check") { app, builder, _ in
            let current = try await builder.createAgent(named: "current")
            _ = try await builder.createAgent(named: "silent", status: .offline)
            let sql = try app.db.requireSQL()
            try await sql.raw("UPDATE agents SET protocol_major = 1 WHERE id = \(bind: current.requireID())").run()

            let result = try await run(app)
            #expect(!result.blocked)
            #expect(result.lines.first == "1 of 2 agent(s) can work with dev.")
            #expect(result.lines.last == "  silent (1.0.0, offline)")
        }
    }

    @Test("A database from before protocols were recorded is read, and its agents hold the update back")
    func readsAnOlderSchema() async throws {
        try await withProjectApp(prefix: "update-check") { app, builder, _ in
            _ = try await builder.createAgent(named: "old", version: "v0.1.2")
            try await AddAgentProtocolSupport().revert(on: app.db)
            let name = AddAgentProtocolSupport().name
            try await MigrationLog.query(on: app.db).filter(\.$name == name).delete()

            let result = try await run(app)
            #expect(result.blocked)
            #expect(result.lines.first == "1 of 1 agent(s) can't work with dev:")
            // It only looked: the migration is still to be done.
            #expect(try await MigrationLog.query(on: app.db).filter(\.$name == name).count() == 0)
        }
    }

    @Test("A database that a newer version has changed is refused")
    func refusesANewerDatabase() async throws {
        try await withTestApp { app in
            try await MigrationLog(name: "App.FromTheFuture", batch: 9999).save(on: app.db)
            let result = try await run(app)
            #expect(result.blocked)
            #expect(result.lines.first?.contains("can't use this database") == true)
        }
    }

    @Test("An empty database has no agents to leave behind")
    func acceptsAnEmptyDatabase() async throws {
        let name = try await PostgresTestDatabases.shared.createBareDatabaseForTest()
        let app = try await Application.makeForTesting(database: name, owningDatabase: true)
        app.registerMigrations()
        let agents = try await UpdateCheck.agents(in: app.db, migrations: app.migrations, logger: app.logger)
        #expect(agents.isEmpty)
        try await app.shutdownForTesting()
    }
}
