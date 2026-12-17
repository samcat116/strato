import Fluent
import SQLKit

/// STR-378: a fencing token for each tenure of a site's network controller.
///
/// `sites.network_controller_epoch` is maintained by the database, not by the
/// code paths that change `network_controller_agent_id` (the sites API,
/// auto-designation, re-validation at registration, agent deregistration).
/// Any update that changes the designation — to another agent, to none, or
/// back — draws a fresh value from one cluster-wide sequence in the same
/// statement, so the pair read from one row always belongs together. The
/// trigger also refuses to lower the column, so a stale model save cannot
/// rewind it.
///
/// A sequence rather than a per-site counter: the epoch is compared with the
/// value the previous controller left in the shared OVN northbound database,
/// and a site that is deleted and recreated against the same NB must still
/// come out ahead of the old site's last epoch.
struct AddSiteNetworkControllerEpoch: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("CREATE SEQUENCE site_network_controller_epoch_seq AS bigint MINVALUE 1").run()
        try await sql.raw(
            """
            ALTER TABLE sites ADD COLUMN network_controller_epoch bigint NOT NULL
                DEFAULT nextval('site_network_controller_epoch_seq')
                CHECK (network_controller_epoch > 0)
            """
        ).run()
        try await sql.raw(
            "ALTER SEQUENCE site_network_controller_epoch_seq OWNED BY sites.network_controller_epoch"
        ).run()
        try await sql.raw(
            """
            CREATE FUNCTION advance_site_network_controller_epoch() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                IF NEW.network_controller_agent_id IS DISTINCT FROM OLD.network_controller_agent_id THEN
                    NEW.network_controller_epoch := nextval('site_network_controller_epoch_seq');
                ELSIF NEW.network_controller_epoch < OLD.network_controller_epoch THEN
                    NEW.network_controller_epoch := OLD.network_controller_epoch;
                END IF;
                RETURN NEW;
            END $$
            """
        ).run()
        try await sql.raw(
            """
            CREATE TRIGGER advance_site_network_controller_epoch BEFORE UPDATE ON sites
            FOR EACH ROW EXECUTE FUNCTION advance_site_network_controller_epoch()
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("DROP TRIGGER advance_site_network_controller_epoch ON sites").run()
        try await sql.raw("DROP FUNCTION advance_site_network_controller_epoch()").run()
        try await sql.raw("ALTER TABLE sites DROP COLUMN network_controller_epoch").run()
    }
}
