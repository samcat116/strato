import Fluent
import SQLKit

/// Removes a load balancer backend together with the VM interface it targets
/// (STR-457).
///
/// The reference was `SET NULL`, so deleting a VM or detaching an interface
/// left a backend with neither an interface nor an address. Nothing could send
/// traffic to it or report on it again, yet it stayed in the list with the
/// health it had last. Backends that name an address have no interface and are
/// not affected.
struct RemoveBackendsWithTheirInterface: AsyncMigration {
    private static let constraint = "load_balancer_backends_interface_id_fkey"

    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else {
            preconditionFailure("RemoveBackendsWithTheirInterface requires SQLKit")
        }
        // The rule changes first: a replica that still runs during the upgrade
        // can then no longer leave a row behind after the cleanup.
        try await Self.setDeleteRule("CASCADE", on: sql)
        try await sql.raw(
            """
            DELETE FROM load_balancer_backends
            WHERE interface_id IS NULL AND address IS NULL
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else {
            preconditionFailure("RemoveBackendsWithTheirInterface requires SQLKit")
        }
        try await Self.setDeleteRule("SET NULL", on: sql)
    }

    private static func setDeleteRule(_ rule: String, on sql: any SQLDatabase) async throws {
        // Plain DROP, not IF EXISTS: if the name ever drifts, fail instead of
        // leaving the old rule in place beside the new one.
        try await sql.raw(
            """
            ALTER TABLE load_balancer_backends
              DROP CONSTRAINT \(ident: constraint),
              ADD CONSTRAINT \(ident: constraint)
                FOREIGN KEY (interface_id)
                REFERENCES vm_network_interfaces (id) ON DELETE \(unsafeRaw: rule)
            """
        ).run()
    }
}
