import Fluent
import SQLKit

/// The history of every label (issue #1839).
///
/// Triggers write it rather than the code that changes a label, so a change
/// can't be saved without its record: whichever path it takes, the row that is
/// stored is the row that is compared, in the same transaction. Who did it is
/// the one thing the database can't see, and comes from `LabelChange.attribute`.
///
/// They run as the transaction commits, not when the row is written: until then
/// everybody still sees the old labels, so that is when the change happened, and
/// the organization it is recorded in is the one the resource is in by then.
///
/// Nothing in the table references another one, because the record outlives the
/// resource and whoever changed it.
struct RecordLabelChanges: AsyncMigration {
    /// The tables that had labels by then, and what their rows are called. Later
    /// ones call `record(on:as:in:)` where they are made.
    static let tables: [(name: String, type: IAMNodeType)] = [
        ("organizations", .organization), ("organizational_units", .organizationalUnit), ("projects", .project),
        ("vms", .virtualMachine), ("sandboxes", .sandbox), ("images", .image), ("volumes", .volume),
        ("volume_snapshots", .volumeSnapshot), ("sandbox_snapshots", .sandboxSnapshot),
        ("vm_snapshots", .vmSnapshot), ("logical_networks", .network), ("floating_ips", .floatingIP),
        ("load_balancers", .loadBalancer), ("security_groups", .securityGroup), ("dns_zones", .dnsZone),
        ("dns_records", .dnsRecord), ("service_accounts", .serviceAccount), ("sites", .site), ("agents", .agent),
    ]

    func prepare(on database: any Database) async throws {
        // Its table locks have to last until the triggers are there.
        try await database.transaction { try await install(on: $0) }
    }

    private func install(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            CREATE TABLE label_changes (
                id uuid PRIMARY KEY,
                resource_type text NOT NULL,
                resource_id uuid NOT NULL,
                resource_name text,
                organization_id uuid,
                project_id uuid,
                key text NOT NULL,
                old_value text,
                new_value text,
                actor_type text NOT NULL
                    CHECK (actor_type IN ('user', 'service_account', 'workload', 'system')),
                actor_id uuid,
                created_at timestamptz NOT NULL
            )
            """
        ).run()
        try await sql.raw(
            "CREATE INDEX idx_label_changes_resource ON label_changes (resource_type, resource_id, created_at)"
        ).run()
        try await sql.raw(
            "CREATE INDEX idx_label_changes_organization ON label_changes (organization_id, created_at)"
        ).run()

        try await sql.raw(
            """
            CREATE FUNCTION label_changes_reject_row_change() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                RAISE EXCEPTION 'label_changes is append-only; % is not permitted', TG_OP;
            END $$
            """
        ).run()
        try await sql.raw(
            """
            CREATE TRIGGER label_changes_append_only BEFORE UPDATE OR DELETE ON label_changes
            FOR EACH ROW EXECUTE FUNCTION label_changes_reject_row_change()
            """
        ).run()

        // `clock_timestamp()`, not the transaction's start: the row stays locked
        // until the commit, so two changes of one resource get the times they
        // happened in, even when the later one's transaction began first.
        try await sql.raw(
            """
            CREATE FUNCTION insert_label_changes(kind text, resource jsonb, previous jsonb) RETURNS void
            LANGUAGE plpgsql AS $$
            DECLARE
                project uuid := (resource->>'project_id')::uuid;
                organization uuid := (resource->>'organization_id')::uuid;
                folder uuid := (resource->>'organizational_unit_id')::uuid;
                actor text := COALESCE(NULLIF(current_setting('strato.label_actor', true), ''), 'system');
                instant timestamptz := clock_timestamp();
            BEGIN
                IF kind = 'organization' THEN
                    organization := (resource->>'id')::uuid;
                ELSIF kind = 'project' THEN
                    project := (resource->>'id')::uuid;
                ELSIF kind = 'dns_record' THEN
                    SELECT z.project_id INTO project FROM dns_zones z WHERE z.id = (resource->>'zone_id')::uuid;
                END IF;
                IF kind <> 'project' AND project IS NOT NULL THEN
                    SELECT p.organization_id, p.organizational_unit_id INTO organization, folder
                    FROM projects p WHERE p.id = project;
                END IF;
                IF organization IS NULL AND folder IS NOT NULL THEN
                    SELECT f.organization_id INTO organization FROM organizational_units f WHERE f.id = folder;
                END IF;

                INSERT INTO label_changes (
                    id, resource_type, resource_id, resource_name, organization_id, project_id,
                    key, old_value, new_value, actor_type, actor_id, created_at)
                SELECT gen_random_uuid(), kind, (resource->>'id')::uuid,
                    COALESCE(resource->>'name', resource->>'address'), organization, project,
                    key, before.value, after.value,
                    split_part(actor, ':', 1), NULLIF(split_part(actor, ':', 2), '')::uuid, instant
                FROM jsonb_each_text(previous) before
                FULL JOIN jsonb_each_text(resource->'labels') after USING (key)
                WHERE before.value IS DISTINCT FROM after.value;
            END $$
            """
        ).run()
        try await sql.raw(
            """
            CREATE FUNCTION record_label_changes() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                PERFORM insert_label_changes(
                    TG_ARGV[0], to_jsonb(NEW), CASE WHEN TG_OP = 'UPDATE' THEN OLD.labels ELSE '{}'::jsonb END);
                RETURN NULL;
            END $$
            """
        ).run()

        for table in Self.tables {
            // An older control plane still writes during an upgrade. What it changed
            // between the two steps below would be missing for good.
            try await sql.raw("LOCK TABLE \(ident: table.name) IN SHARE ROW EXCLUSIVE MODE").run()
            // The history starts with the labels that are already there.
            try await sql.raw(
                """
                SELECT insert_label_changes(\(literal: table.type.rawValue), to_jsonb(r), '{}'::jsonb)
                FROM \(ident: table.name) r WHERE r.labels <> '{}'::jsonb
                """
            ).run()
            try await Self.record(on: table.name, as: table.type, in: sql)
        }
    }

    /// Records the changes of labels in `table` from now on.
    static func record(on table: String, as type: IAMNodeType, in sql: any SQLDatabase) async throws {
        try await record(on: table, named: type.rawValue, in: sql)
    }

    /// Records the changes under a type that only the history knows.
    static func record(on table: String, named type: String, in sql: any SQLDatabase) async throws {
        try await sql.raw(
            """
            CREATE CONSTRAINT TRIGGER record_new_labels AFTER INSERT ON \(ident: table)
            DEFERRABLE INITIALLY DEFERRED
            FOR EACH ROW WHEN (NEW.labels <> '{}'::jsonb)
            EXECUTE FUNCTION record_label_changes(\(literal: type))
            """
        ).run()
        try await sql.raw(
            """
            CREATE CONSTRAINT TRIGGER record_changed_labels AFTER UPDATE OF labels ON \(ident: table)
            DEFERRABLE INITIALLY DEFERRED
            FOR EACH ROW WHEN (NEW.labels IS DISTINCT FROM OLD.labels)
            EXECUTE FUNCTION record_label_changes(\(literal: type))
            """
        ).run()
    }

    static func stopRecording(on table: String, in sql: any SQLDatabase) async throws {
        try await sql.raw("DROP TRIGGER record_changed_labels ON \(ident: table)").run()
        try await sql.raw("DROP TRIGGER record_new_labels ON \(ident: table)").run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        for table in Self.tables {
            try await Self.stopRecording(on: table.name, in: sql)
        }
        try await sql.raw("DROP FUNCTION record_label_changes()").run()
        try await sql.raw("DROP FUNCTION insert_label_changes(text, jsonb, jsonb)").run()
        try await sql.raw("DROP TABLE label_changes").run()
        try await sql.raw("DROP FUNCTION label_changes_reject_row_change()").run()
    }
}

/// Every table with labels.
enum LabeledTables {
    static let all = RecordLabelChanges.tables + [(ObjectStorageBucket.schema, .bucket)]
}
