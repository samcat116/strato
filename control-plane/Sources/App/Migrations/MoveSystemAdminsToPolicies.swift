import Fluent
import SQLKit

/// System admins become policies (#2008): each person with the flag gets a policy
/// for the whole installation that names them.
///
/// A policy without an organization is one of these. The database refuses any
/// other, so no code path can make a policy that reaches past an organization, or
/// an organization's policy that lists `system-admin`.
///
/// `users.is_system_admin` stays for servers that aren't updated yet, and nothing
/// here reads it. Triggers keep it in step both ways, so that an administrator who
/// is added or removed on one server is so on all of them. Someone with an end
/// date is no administrator to an older server, which couldn't tell when to stop.
/// `DropColumnsOfOlderAccess` removes the column and the triggers.
struct MoveSystemAdminsToPolicies: AsyncMigration {
    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()

        try await sql.raw(
            """
            ALTER TABLE policies
            ALTER COLUMN organization_id DROP NOT NULL,
            ADD CONSTRAINT ck_policies_installation CHECK (
                (organization_id IS NULL) = ('system-admin' = ANY (permissions))
                AND (organization_id IS NOT NULL
                    OR (effect = 'allow' AND cardinality(permissions) = 1 AND condition IS NULL)))
            """
        ).run()
        try await sql.raw(
            "CREATE UNIQUE INDEX uq_policies_installation_name ON policies (name) WHERE organization_id IS NULL"
        ).run()

        try await Self.keepFlagInStep(on: sql)

        // The trigger makes the policies.
        try await sql.raw("UPDATE users SET is_system_admin = true WHERE is_system_admin").run()
    }

    func revert(on database: any Database) async throws {
        let sql = try database.requireSQL()
        // The flags already say who has no end date. Deleting the policies must
        // not clear them.
        try await Self.leaveFlagAlone(on: sql)
        try await sql.raw("DELETE FROM policies WHERE organization_id IS NULL").run()
        try await sql.raw("DROP INDEX uq_policies_installation_name").run()
        try await sql.raw(
            """
            ALTER TABLE policies DROP CONSTRAINT ck_policies_installation,
            ALTER COLUMN organization_id SET NOT NULL
            """
        ).run()
    }

    /// Keeps the flag and the policies saying the same, whichever is changed.
    static func keepFlagInStep(on sql: any SQLDatabase) async throws {
        // The IDs are `RoleBinding.noRoleID` and `IAMNode.platform`. An older
        // server doesn't find the row, because it knows that place by another ID.
        try await sql.raw(
            """
            CREATE FUNCTION follow_system_admin_flag() RETURNS trigger LANGUAGE plpgsql AS $$
            DECLARE
                new_id uuid := gen_random_uuid();
                base text;
            BEGIN
                IF NOT NEW.is_system_admin THEN
                    DELETE FROM role_bindings
                    WHERE node_type = 'platform' AND principal_type = 'user' AND principal_id = NEW.id
                        AND expires_at IS NULL;
                    RETURN NULL;
                END IF;
                IF EXISTS (
                    SELECT 1 FROM role_bindings
                    WHERE node_type = 'platform' AND principal_type = 'user' AND principal_id = NEW.id
                        AND expires_at IS NULL)
                THEN
                    RETURN NULL;
                END IF;
                base := concat_ws('-',
                    NULLIF(btrim(left(regexp_replace(lower(NEW.username), '[^a-z0-9]+', '-', 'g'), 40), '-'), ''),
                    'system-admin');
                IF EXISTS (SELECT 1 FROM policies WHERE organization_id IS NULL AND name = base) THEN
                    base := base || '-' || left(new_id::text, 8);
                END IF;
                INSERT INTO policies (id, organization_id, name, effect, permissions, created_at, updated_at)
                VALUES (new_id, NULL, base, 'allow', ARRAY['system-admin'], now(), now());
                INSERT INTO role_bindings
                    (id, principal_type, principal_id, role_id, node_type, node_id, condition, created_at, policy_id)
                VALUES (gen_random_uuid(), 'user', NEW.id, \(literal: RoleBinding.noRoleID.uuidString), 'platform',
                    \(literal: IAMNode.platform.id.uuidString), 'see the policy', now(), new_id);
                RETURN NULL;
            END
            $$
            """
        ).run()
        try await sql.raw(
            """
            CREATE FUNCTION write_system_admin_flag() RETURNS trigger LANGUAGE plpgsql AS $$
            DECLARE
                person uuid := CASE TG_OP WHEN 'DELETE' THEN OLD.principal_id ELSE NEW.principal_id END;
                lasting boolean := EXISTS (
                    SELECT 1 FROM role_bindings
                    WHERE node_type = 'platform' AND principal_type = 'user' AND principal_id = person
                        AND expires_at IS NULL);
            BEGIN
                UPDATE users SET is_system_admin = lasting WHERE id = person AND is_system_admin <> lasting;
                RETURN NULL;
            END
            $$
            """
        ).run()
        for trigger in triggers {
            try await sql.raw(
                """
                CREATE TRIGGER \(ident: trigger.name) AFTER \(unsafeRaw: trigger.event) ON \(ident: trigger.table)
                FOR EACH ROW WHEN (\(unsafeRaw: trigger.condition)) EXECUTE FUNCTION \(ident: trigger.function)()
                """
            ).run()
        }
    }

    static func leaveFlagAlone(on sql: any SQLDatabase) async throws {
        for trigger in triggers {
            try await sql.raw("DROP TRIGGER \(ident: trigger.name) ON \(ident: trigger.table)").run()
        }
        try await sql.raw("DROP FUNCTION follow_system_admin_flag()").run()
        try await sql.raw("DROP FUNCTION write_system_admin_flag()").run()
    }

    private struct Trigger {
        let name: String
        let table: String
        let event: String
        let condition: String
        let function: String
    }

    private static let triggers = [
        Trigger(
            name: "trg_users_new_system_admin", table: "users", event: "INSERT", condition: "NEW.is_system_admin",
            function: "follow_system_admin_flag"),
        Trigger(
            name: "trg_users_system_admin", table: "users", event: "UPDATE OF is_system_admin", condition: "true",
            function: "follow_system_admin_flag"),
        Trigger(
            name: "trg_role_bindings_system_admin", table: "role_bindings", event: "INSERT OR UPDATE",
            condition: "NEW.node_type = 'platform'", function: "write_system_admin_flag"),
        Trigger(
            name: "trg_role_bindings_no_system_admin", table: "role_bindings", event: "DELETE",
            condition: "OLD.node_type = 'platform'", function: "write_system_admin_flag"),
    ]
}
