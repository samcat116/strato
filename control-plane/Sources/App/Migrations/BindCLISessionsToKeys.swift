import Fluent
import SQLKit

/// The key that a CLI login is bound to (RFC 9449), and the address that it was
/// made at. Null for logins of clients without a key.
struct BindCLISessionsToKeys: AsyncMigration {
    private static let tables = ["oauth_device_authorizations", "cli_sessions"]

    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()
        for table in Self.tables {
            try await sql.raw(
                """
                ALTER TABLE \(ident: table)
                    ADD COLUMN dpop_key_thumbprint text,
                    ADD COLUMN dpop_server text,
                    ADD CONSTRAINT \(ident: "\(table)_dpop_check")
                        CHECK ((dpop_key_thumbprint IS NULL) = (dpop_server IS NULL))
                """
            ).run()
        }
    }

    /// An older build would take the token of a bound login from anyone, so
    /// these logins end.
    func revert(on database: any Database) async throws {
        let sql = try database.requireSQL()
        for table in Self.tables {
            try await sql.raw("DELETE FROM \(ident: table) WHERE dpop_key_thumbprint IS NOT NULL").run()
            try await sql.raw(
                "ALTER TABLE \(ident: table) DROP COLUMN dpop_key_thumbprint, DROP COLUMN dpop_server"
            ).run()
        }
    }
}
