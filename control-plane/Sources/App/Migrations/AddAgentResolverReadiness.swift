import Fluent
import SQLKit

/// Keeps `ResolverCapability`'s verdict about each agent in a generated column,
/// with an index of the agents that can't run the resolver. PostgreSQL updates
/// it whenever a report changes one of its inputs, so no write path can forget.
///
/// The function spells out the wire values of the enums it compares, because a
/// migration must not change with the code. `ResolverCapabilityTests` holds it
/// to `Agent.effectiveResolverCapable`; a new rule needs a new migration.
struct AddAgentResolverReadiness: AsyncMigration {
    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw(
            """
            CREATE FUNCTION agent_resolver_ready(
                resolver_capable boolean, received_at timestamptz, observations jsonb[]
            ) RETURNS boolean LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
                SELECT (
                    resolver_capable
                    AND received_at IS NOT NULL
                    AND (
                        SELECT bool_and(
                            observation->>'desiredState' = 'required'
                            AND observation->>'compatibility' = 'compatible'
                            AND observation->>'functionalState' IN ('healthy', 'degraded'))
                        FROM unnest(observations) AS observation
                        WHERE observation->'affectedCapabilities' @> '["network_resolver"]'::jsonb
                    )
                ) IS TRUE
            $$
            """
        ).run()
        try await sql.raw(
            """
            ALTER TABLE agents ADD COLUMN resolver_ready boolean NOT NULL GENERATED ALWAYS AS (
                agent_resolver_ready(resolver_capable, dependency_observations_received_at, dependency_observations)
            ) STORED
            """
        ).run()
        try await sql.raw(
            "CREATE INDEX ix_agents_resolver_not_ready ON agents (site_id, name COLLATE \"C\") WHERE NOT resolver_ready"
        ).run()
    }

    func revert(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw("ALTER TABLE agents DROP COLUMN resolver_ready").run()
        try await sql.raw("DROP FUNCTION agent_resolver_ready(boolean, timestamptz, jsonb[])").run()
    }
}
