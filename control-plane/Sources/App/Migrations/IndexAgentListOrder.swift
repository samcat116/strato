import Fluent
import SQLKit

/// Matches AgentCandidate's exact microsecond key. Extracting from a UTC
/// timestamp (without time zone) keeps the expression immutable.
struct IndexAgentListOrder: AsyncMigration {
    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw(
            """
            CREATE INDEX ix_agents_list_order ON agents (
                (COALESCE((extract(epoch from created_at AT TIME ZONE 'UTC') * 1000000)::bigint,
                    9223372036854775807)) DESC, id DESC)
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        try await database.requireSQL().raw("DROP INDEX ix_agents_list_order").run()
    }
}
