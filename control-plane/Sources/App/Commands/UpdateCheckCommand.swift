import Fluent
import SQLKit
import StratoShared
import Vapor

/// Whether this build can take over the database of the version that runs now:
/// it knows the schema, nothing in it has to be converted first, and every agent
/// speaks its protocol (#2135).
///
/// It reads the database of an older version, before any migration, so it asks
/// for as little as it can and copes with columns that aren't there yet.
struct UpdateCheck: Sendable, Equatable {
    struct Agent: Sendable, Equatable {
        let name: String
        let version: String
        let status: String
        /// The protocol major of its last registration. 0 for an agent of a
        /// control plane from before majors were recorded. Nil if it hasn't
        /// connected since they are, which this update doesn't change.
        let protocolMajor: Int?
        let desiredVersion: String?
    }

    /// Connects to this build once it runs.
    var ready: [Agent] = []
    /// Can't register with this build, but has it assigned already, which the
    /// update-only bridge still hands out.
    var updatesItself: [Agent] = []
    var leftBehind: [Agent] = []
    var unknown: [Agent] = []

    init(agents: [Agent], version: String, protocolMajor: Int = Int(AgentProtocolCompatibility.major)) {
        for agent in agents {
            if agent.protocolMajor == protocolMajor {
                ready.append(agent)
            } else if let desired = agent.desiredVersion,
                AgentVersionTarget.canonical(desired) == AgentVersionTarget.canonical(version)
            {
                updatesItself.append(agent)
            } else if agent.protocolMajor == nil {
                unknown.append(agent)
            } else {
                leftBehind.append(agent)
            }
        }
    }

    /// Changes nothing. Throws if the database belongs to a newer version, or if a
    /// migration needs something done first.
    /// `migrations` are all that this build knows.
    static func agents(in database: any Database, migrations: Migrations, logger: Logger) async throws -> [Agent] {
        try await database.withConnection { connection in
            let sql = try connection.requireSQL()
            let exists = try await sql.raw(
                "SELECT to_regclass('agents') IS NOT NULL AND to_regclass('_fluent_migrations') IS NOT NULL AS exists"
            ).first()
            guard try exists?.decode(column: "exists", as: Bool.self) == true else { return [] }

            let migrator = Migrator(
                databaseFactory: { _ in connection }, migrations: migrations, on: connection.eventLoop)
            let pending = try await SchemaMigrator.previewCompatiblePrepareBatch(
                migrator: migrator, on: connection, logger: logger)
            try await SchemaMigrator.requireReady(for: pending, on: connection)

            // Through JSON, a column that this version of the table lacks is
            // null, not an error.
            return try await sql.raw(
                """
                SELECT name, version, status::text AS status,
                    CASE WHEN fields ? 'protocol_major' THEN (fields->>'protocol_major')::bigint ELSE 0 END
                        AS protocol_major,
                    fields->>'update_desired_version' AS desired_version
                FROM (SELECT name, version, status, to_jsonb(agents) AS fields FROM agents) AS known
                ORDER BY name
                """
            ).all().map { row in
                Agent(
                    name: try row.decode(column: "name", as: String.self),
                    version: try row.decode(column: "version", as: String.self),
                    status: try row.decode(column: "status", as: String.self),
                    protocolMajor: try row.decode(column: "protocol_major", as: Int?.self),
                    desiredVersion: try row.decode(column: "desired_version", as: String?.self))
            }
        }
    }

    func report(version: String, protocolMajor: Int = Int(AgentProtocolCompatibility.major)) -> [String] {
        let total = ready.count + updatesItself.count + leftBehind.count + unknown.count
        guard total > 0 else { return ["No agents are enrolled."] }
        var lines: [String] = []
        if leftBehind.isEmpty {
            lines.append("\(ready.count) of \(total) agent(s) can work with \(version).")
        } else {
            lines.append("\(leftBehind.count) of \(total) agent(s) can't work with \(version):")
            lines += leftBehind.map { agent in
                let major = agent.protocolMajor ?? 0
                let spoken = major == 0 ? "a protocol from before version 1" : "protocol \(major)"
                return "  \(Self.describe(agent)) speaks \(spoken), and \(version) needs protocol \(protocolMajor)"
            }
        }
        if !updatesItself.isEmpty {
            lines.append("These can't connect to \(version) yet, but have it assigned and install it then:")
            lines += updatesItself.map { "  \(Self.describe($0))" }
        }
        if !unknown.isEmpty {
            lines.append("These haven't connected in a long time, so their protocol isn't known:")
            lines += unknown.map { "  \(Self.describe($0))" }
        }
        return lines
    }

    private static func describe(_ agent: Agent) -> String {
        "\(agent.name) (\(agent.version), \(agent.status))"
    }
}

/// `App update-check`: whether this build can take over from the version that
/// runs now. `deploy/compose/update.sh` runs it from the new image while the
/// old control plane still serves, so `ControlPlaneMain` starts it without
/// migrating the database.
struct UpdateCheckCommand: AsyncCommand {
    static let name = "update-check"
    /// Tells "this update has to wait" from any other failure.
    static let blockedExitCode: Int32 = 3

    struct Signature: CommandSignature {}

    /// The update has to wait, and the output says why.
    struct Blocked: Error {}

    var help: String {
        "Check that every agent can work with this version, before you update to it. Changes nothing."
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let app = context.application
        let version = BuildInfo.version(configuration: app.controlPlaneConfiguration)
        let agents: [UpdateCheck.Agent]
        do {
            agents = try await UpdateCheck.agents(in: app.db, migrations: app.migrations, logger: app.logger)
        } catch SchemaMigrationError.unsupportedAppliedCatalog(let names) {
            context.console.print(
                "\(version) can't use this database, because it doesn't know \(names.count) change(s) made to it. "
                    + "It is probably older than the version that runs now.")
            throw Blocked()
        } catch let error as DropOlderRules.RulesRemain {
            context.console.print(error.description)
            throw Blocked()
        }
        let check = UpdateCheck(agents: agents, version: version)
        for line in check.report(version: version) { context.console.print(line) }
        guard check.leftBehind.isEmpty else { throw Blocked() }
    }
}
