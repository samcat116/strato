import Fluent
import SQLKit

/// Remembers when each address of a network was last given back (#2222), so
/// that `IPAMService` can hand out the one that has been free the longest.
///
/// Triggers write it, because addresses leave through many paths, most of them
/// cascades from the interface or the workload. Nothing references the network:
/// a foreign key would make every release lock its row.
struct RecordReleasedAddresses: AsyncMigration {
    /// The tables whose rows hold an address of a network, and its column.
    private static let holders = [
        (table: "vm_interface_addresses", column: "address"),
        (table: "sandbox_interface_addresses", column: "address"),
        (table: "load_balancers", column: "vip"),
    ]

    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw(
            """
            CREATE TABLE released_addresses (
                logical_network_id uuid NOT NULL,
                address inet NOT NULL,
                released_at timestamptz NOT NULL,
                PRIMARY KEY (logical_network_id, address)
            )
            """
        ).run()
        // The time of the release and not of the transaction's start, so that
        // two releases keep the order they happened in.
        try await sql.raw(
            """
            CREATE FUNCTION record_released_address() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                INSERT INTO released_addresses (logical_network_id, address, released_at)
                VALUES (OLD.logical_network_id, (to_jsonb(OLD)->>TG_ARGV[0])::inet, clock_timestamp())
                ON CONFLICT (logical_network_id, address) DO UPDATE SET released_at = EXCLUDED.released_at;
                RETURN NULL;
            END $$
            """
        ).run()
        for holder in Self.holders {
            try await sql.raw(
                """
                CREATE TRIGGER \(ident: holder.table + "_record_release") AFTER DELETE ON \(ident: holder.table)
                FOR EACH ROW EXECUTE FUNCTION record_released_address(\(literal: holder.column))
                """
            ).run()
        }
        try await sql.raw(
            """
            CREATE FUNCTION forget_released_addresses() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                DELETE FROM released_addresses WHERE logical_network_id = OLD.id;
                RETURN NULL;
            END $$
            """
        ).run()
        try await sql.raw(
            """
            CREATE TRIGGER logical_networks_forget_releases AFTER DELETE ON logical_networks
            FOR EACH ROW EXECUTE FUNCTION forget_released_addresses()
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw("DROP TRIGGER logical_networks_forget_releases ON logical_networks").run()
        for holder in Self.holders {
            try await sql.raw(
                "DROP TRIGGER \(ident: holder.table + "_record_release") ON \(ident: holder.table)"
            ).run()
        }
        try await sql.raw("DROP FUNCTION forget_released_addresses()").run()
        try await sql.raw("DROP FUNCTION record_released_address()").run()
        try await sql.raw("DROP TABLE released_addresses").run()
    }
}
