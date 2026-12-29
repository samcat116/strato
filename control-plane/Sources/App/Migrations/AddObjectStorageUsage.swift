import Fluent
import SQLKit

/// How much projects have in their buckets, as measured (#1684).
struct AddObjectStorageUsage: AsyncMigration {
    private static let columns: KeyValuePairs = [
        "object_storage_accounts": [
            "used_bytes", "object_count", "recent_requests", "recent_received_bytes", "recent_sent_bytes",
        ],
        "object_storage_buckets": ["used_bytes", "object_count"],
    ]

    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        for (table, columns) in Self.columns {
            for column in columns {
                try await sql.raw("ALTER TABLE \(ident: table) ADD COLUMN \(ident: column) bigint").run()
            }
            try await sql.raw("ALTER TABLE \(ident: table) ADD COLUMN measured_at timestamp with time zone").run()
        }
        try await sql.raw(
            "ALTER TABLE object_storage_accounts ADD COLUMN agent_measured_at timestamp with time zone"
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        try await sql.raw("ALTER TABLE object_storage_accounts DROP COLUMN agent_measured_at").run()
        for (table, columns) in Self.columns {
            for column in columns + ["measured_at"] {
                try await sql.raw("ALTER TABLE \(ident: table) DROP COLUMN \(ident: column)").run()
            }
        }
    }
}
