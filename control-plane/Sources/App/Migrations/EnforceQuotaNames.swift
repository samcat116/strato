import Fluent
import SQLKit

/// The existing scope/name/environment constraints leave NULL environments
/// distinct. Keep every existing quota and its limits, renaming only duplicates.
struct EnforceQuotaNames: AsyncMigration {
    private let scopes = ["organization_id", "organizational_unit_id", "project_id"]

    func prepare(on database: any Database) async throws {
        try await database.transaction { db in
            guard let sql = db as? any SQLDatabase else { preconditionFailure("SQL required") }
            try await sql.raw("LOCK TABLE resource_quotas IN SHARE ROW EXCLUSIVE MODE").run()
            for scope in scopes {
                // Preserve the oldest name. A generated suffix must also avoid
                // names that an operator already chose.
                try await sql.raw(
                    """
                    DO $$
                    DECLARE
                        duplicate record;
                        candidate text;
                        suffix integer;
                    BEGIN
                        FOR duplicate IN
                            SELECT * FROM (
                                SELECT id, name, \(ident: scope) AS owner_id,
                                    row_number() OVER (PARTITION BY \(ident: scope), name ORDER BY created_at, id) AS n
                                FROM resource_quotas WHERE environment IS NULL AND \(ident: scope) IS NOT NULL
                            ) q WHERE n > 1 ORDER BY id
                        LOOP
                            suffix := 1;
                            LOOP
                                suffix := suffix + 1;
                                candidate := left(duplicate.name, 127 - length(suffix::text)) || '-' || suffix;
                                EXIT WHEN NOT EXISTS (
                                    SELECT FROM resource_quotas WHERE \(ident: scope) = duplicate.owner_id
                                        AND environment IS NULL AND name = candidate
                                );
                            END LOOP;
                            UPDATE resource_quotas SET name = candidate WHERE id = duplicate.id;
                        END LOOP;
                    END
                    $$
                    """
                ).run()
                let index = "uq_quota_name_" + scope
                try await sql.raw(
                    """
                    CREATE UNIQUE INDEX \(ident: index) ON resource_quotas (\(ident: scope), name)
                    WHERE environment IS NULL AND \(ident: scope) IS NOT NULL
                    """
                ).run()
            }
        }
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        for scope in scopes {
            try await sql.raw("DROP INDEX \(ident: "uq_quota_name_" + scope)").run()
        }
    }
}
