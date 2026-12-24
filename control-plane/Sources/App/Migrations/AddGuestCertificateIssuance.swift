import Fluent
import SQLKit

/// STR-167: what decides whether a guest may be issued an X.509 certificate,
/// and the root it chains to.
///
/// `placement_generation` counts a guest's host changes. The database maintains
/// it, not the code paths that move a guest (placement, live migration,
/// adoption), for the reason STR-378's controller epoch is: a path that forgot
/// would leave the previous host able to renew. The trigger also ignores any
/// value a model save writes, so a stale snapshot cannot rewind it.
struct AddGuestCertificateIssuance: AsyncMigration {
    private static let guestTables = ["vms", "sandboxes"]

    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }

        try await sql.raw(
            """
            CREATE FUNCTION advance_guest_placement_generation() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                NEW.placement_generation := OLD.placement_generation;
                IF NEW.hypervisor_id IS DISTINCT FROM OLD.hypervisor_id THEN
                    NEW.placement_generation := OLD.placement_generation + 1;
                END IF;
                RETURN NEW;
            END $$
            """
        ).run()
        for table in Self.guestTables {
            try await sql.raw(
                "ALTER TABLE \(unsafeRaw: table) ADD COLUMN placement_generation bigint NOT NULL DEFAULT 1"
            ).run()
            try await sql.raw(
                """
                CREATE TRIGGER advance_guest_placement_generation BEFORE UPDATE ON \(unsafeRaw: table)
                FOR EACH ROW EXECUTE FUNCTION advance_guest_placement_generation()
                """
            ).run()
        }

        // Off for every existing guest: a certificate is opt-in. The name is
        // kept while issuance is off, so turning it back on cannot rename a guest.
        try await sql.raw(
            """
            ALTER TABLE workload_registrations
            ADD COLUMN certificate_issuance_enabled boolean NOT NULL DEFAULT false,
            ADD COLUMN certificate_spiffe_id text UNIQUE,
            ADD CONSTRAINT ck_workload_registrations_certificate_name
                CHECK (NOT certificate_issuance_enabled OR certificate_spiffe_id IS NOT NULL)
            """
        ).run()

        try await sql.raw(
            """
            ALTER TABLE org_trust_domains
            ADD COLUMN bundle_pem text,
            ADD COLUMN bundle_sequence bigint NOT NULL DEFAULT 1 CHECK (bundle_sequence > 0)
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            "ALTER TABLE org_trust_domains DROP COLUMN bundle_pem, DROP COLUMN bundle_sequence"
        ).run()
        try await sql.raw(
            """
            ALTER TABLE workload_registrations
            DROP CONSTRAINT ck_workload_registrations_certificate_name,
            DROP COLUMN certificate_issuance_enabled,
            DROP COLUMN certificate_spiffe_id
            """
        ).run()
        for table in Self.guestTables {
            try await sql.raw(
                "DROP TRIGGER advance_guest_placement_generation ON \(unsafeRaw: table)"
            ).run()
            try await sql.raw("ALTER TABLE \(unsafeRaw: table) DROP COLUMN placement_generation").run()
        }
        try await sql.raw("DROP FUNCTION advance_guest_placement_generation()").run()
    }
}
