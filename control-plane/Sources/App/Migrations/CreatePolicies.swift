import Fluent
import SQLKit

/// Policies (#2002): what is allowed or blocked, for whom, where and until when.
///
/// `role_bindings` keeps the names of the ones that allow. Existing rows are
/// linked at startup by `PolicyLinker`, not here: it needs the name of the
/// person and the place, and the same step has to pick up rows that a server
/// from before the upgrade writes later.
struct CreatePolicies: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }

        try await sql.raw(
            """
            CREATE TABLE policies (
                id uuid CONSTRAINT policies_pkey PRIMARY KEY,
                organization_id uuid NOT NULL
                    CONSTRAINT fk_policies_organization REFERENCES organizations (id) ON DELETE CASCADE,
                name text NOT NULL,
                description text,
                effect text NOT NULL CONSTRAINT ck_policies_effect CHECK (effect IN ('allow', 'block')),
                permissions text[] NOT NULL,
                custom_role_id uuid,
                everyone boolean NOT NULL DEFAULT false,
                condition text,
                ends_at timestamptz,
                origin text NOT NULL DEFAULT 'manual'
                    CONSTRAINT ck_policies_origin CHECK (origin IN ('manual', 'sign_in', 'invitation', 'files')),
                origin_ref text,
                revision bigint NOT NULL DEFAULT 1,
                created_by uuid,
                created_at timestamptz,
                updated_at timestamptz,
                CONSTRAINT uq_policies_organization_name UNIQUE (organization_id, name),
                CONSTRAINT ck_policies_everyone_blocks CHECK (effect = 'block' OR NOT everyone),
                CONSTRAINT ck_policies_custom_role CHECK (
                    custom_role_id IS NULL OR (effect = 'allow' AND cardinality(permissions) = 0))
            )
            """
        ).run()

        try await sql.raw(
            """
            CREATE TABLE policy_entries (
                id uuid CONSTRAINT policy_entries_pkey PRIMARY KEY,
                policy_id uuid NOT NULL
                    CONSTRAINT fk_policy_entries_policy REFERENCES policies (id) ON DELETE CASCADE,
                kind text NOT NULL CONSTRAINT ck_policy_entries_kind CHECK (kind IN ('who', 'except', 'where')),
                entity_type text NOT NULL,
                entity_id uuid NOT NULL,
                CONSTRAINT uq_policy_entries UNIQUE (policy_id, kind, entity_type, entity_id)
            )
            """
        ).run()
        try await sql.raw(
            "CREATE INDEX idx_policy_entries_entity ON policy_entries (entity_type, entity_id, kind)"
        ).run()

        // One binding names one pair of its policy. Two policies may name the
        // same pair with the same role, which the old key ruled out.
        try await sql.raw(
            """
            ALTER TABLE role_bindings
            ADD COLUMN policy_id uuid
                CONSTRAINT fk_role_bindings_policy REFERENCES policies (id) ON DELETE CASCADE,
            DROP CONSTRAINT uq_role_bindings_principal_role_node,
            DROP CONSTRAINT ck_role_bindings_condition_unsupported,
            ADD CONSTRAINT ck_role_bindings_condition_unsupported
                CHECK (condition IS NULL OR policy_id IS NOT NULL)
            """
        ).run()
        try await sql.raw(
            """
            CREATE UNIQUE INDEX uq_role_bindings_policy_pair ON role_bindings
            (policy_id, principal_type, principal_id, node_type, node_id) WHERE policy_id IS NOT NULL
            """
        ).run()
        try await sql.raw(
            """
            CREATE UNIQUE INDEX uq_role_bindings_unlinked ON role_bindings
            (principal_type, principal_id, role_id, node_type, node_id) WHERE policy_id IS NULL
            """
        ).run()

        // A block is also kept as a guardrail, for servers from before policies.
        try await sql.raw(
            """
            ALTER TABLE iam_guardrails ADD COLUMN policy_id uuid
            CONSTRAINT fk_iam_guardrails_policy REFERENCES policies (id) ON DELETE CASCADE
            """
        ).run()
        try await sql.raw(
            "CREATE INDEX idx_iam_guardrails_policy ON iam_guardrails (policy_id) WHERE policy_id IS NOT NULL"
        ).run()

        // Bindings are deleted in many places, with the person, the group or the
        // resource they name, and by older servers. The database is the one place
        // that sees all of them.
        try await sql.raw(
            """
            CREATE FUNCTION delete_policies_without_bindings() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                DELETE FROM policies p
                WHERE p.id IN (SELECT policy_id FROM removed WHERE policy_id IS NOT NULL)
                    AND NOT EXISTS (SELECT 1 FROM role_bindings b WHERE b.policy_id = p.id);
                RETURN NULL;
            END
            $$
            """
        ).run()
        try await sql.raw(
            """
            CREATE TRIGGER trg_role_bindings_delete_policies
            AFTER DELETE ON role_bindings REFERENCING OLD TABLE AS removed
            FOR EACH STATEMENT EXECUTE FUNCTION delete_policies_without_bindings()
            """
        ).run()
        try await sql.raw(
            """
            CREATE FUNCTION delete_policies_without_entries() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                DELETE FROM policies p
                WHERE p.id IN (SELECT policy_id FROM removed)
                    AND (NOT EXISTS (
                            SELECT 1 FROM policy_entries e WHERE e.policy_id = p.id AND e.kind = 'where')
                        OR (NOT p.everyone AND NOT EXISTS (
                            SELECT 1 FROM policy_entries e WHERE e.policy_id = p.id AND e.kind = 'who')));
                RETURN NULL;
            END
            $$
            """
        ).run()
        try await sql.raw(
            """
            CREATE TRIGGER trg_policy_entries_delete_policies
            AFTER DELETE ON policy_entries REFERENCING OLD TABLE AS removed
            FOR EACH STATEMENT EXECUTE FUNCTION delete_policies_without_entries()
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }

        // A binding that the older schema can't express would grant something
        // else there, so it goes. The rest keep their role without the policy.
        try await sql.raw("DROP TRIGGER trg_policy_entries_delete_policies ON policy_entries").run()
        try await sql.raw("DROP TRIGGER trg_role_bindings_delete_policies ON role_bindings").run()
        try await sql.raw("DROP FUNCTION delete_policies_without_entries()").run()
        try await sql.raw("DROP FUNCTION delete_policies_without_bindings()").run()
        try await sql.raw("DELETE FROM iam_guardrails WHERE policy_id IS NOT NULL").run()
        try await sql.raw("ALTER TABLE iam_guardrails DROP COLUMN policy_id").run()
        try await sql.raw("DELETE FROM role_bindings WHERE condition IS NOT NULL").run()
        // Of two policies that gave the same role, keep the one that lasts longer.
        try await sql.raw(
            """
            DELETE FROM role_bindings a USING role_bindings b
            WHERE (a.principal_type, a.principal_id, a.role_id, a.node_type, a.node_id)
                    = (b.principal_type, b.principal_id, b.role_id, b.node_type, b.node_id)
                AND (COALESCE(a.expires_at, 'infinity'), a.id) < (COALESCE(b.expires_at, 'infinity'), b.id)
            """
        ).run()
        try await sql.raw("DROP INDEX uq_role_bindings_unlinked").run()
        try await sql.raw(
            """
            ALTER TABLE role_bindings
            DROP CONSTRAINT ck_role_bindings_condition_unsupported,
            DROP COLUMN policy_id,
            ADD CONSTRAINT uq_role_bindings_principal_role_node
                UNIQUE (principal_type, principal_id, role_id, node_type, node_id),
            ADD CONSTRAINT ck_role_bindings_condition_unsupported CHECK (condition IS NULL)
            """
        ).run()
        try await sql.raw("DROP TABLE policy_entries").run()
        try await sql.raw("DROP TABLE policies").run()
    }
}
