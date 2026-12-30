import Fluent
import SQLKit
import Vapor

/// Removes custom roles, guardrails and custom policies, which policies replaced
/// (#2011). What is stored about a built-in role now says its name.
///
/// It doesn't run while a rule is left that still decides something. Converting
/// one is for an administrator to see, and only an older version can.
struct DropOlderRules: AsyncMigration, GuardedMigration {
    /// The last version that has `App convert-rules`.
    static let convertingVersion = "main-418130500974"

    /// Names for the IDs that every installation gives the built-in roles.
    private static func name(of id: SQLQueryString) -> SQLQueryString {
        """
        CASE \(id)
            WHEN '00000000-0000-0000-0000-000000000001' THEN 'viewer'
            WHEN '00000000-0000-0000-0000-000000000002' THEN 'operator'
            WHEN '00000000-0000-0000-0000-000000000003' THEN 'editor'
            WHEN '00000000-0000-0000-0000-000000000004' THEN 'admin'
        END
        """
    }

    private static func id(of name: SQLQueryString) -> SQLQueryString {
        """
        CASE \(name)
            WHEN 'viewer' THEN '00000000-0000-0000-0000-000000000001'
            WHEN 'operator' THEN '00000000-0000-0000-0000-000000000002'
            WHEN 'editor' THEN '00000000-0000-0000-0000-000000000003'
            WHEN 'admin' THEN '00000000-0000-0000-0000-000000000004'
        END
        """
    }

    // MARK: - What is left

    /// What an administrator has to convert or change first.
    struct RulesRemain: Error, Equatable, CustomStringConvertible {
        let rules: [String]

        var description: String {
            """
            This version has no custom roles, guardrails and custom policies any more, and this database still has:
            \(rules.map { "  \($0)" }.joined(separator: "\n"))
            Nothing was changed. Run \(DropOlderRules.convertingVersion), see what 'App convert-rules' makes of them, \
            convert them there with '--apply' and change by hand what it leaves. Then update again.
            """
        }
    }

    func requireReady(on database: any Database) async throws {
        let rules = try await Self.remaining(on: database.requireSQL())
        guard rules.isEmpty else { throw RulesRemain(rules: rules) }
    }

    /// Copes with the schema of any version before this one.
    private static func remaining(on sql: any SQLDatabase) async throws -> [String] {
        func has(_ table: String, _ column: String) async throws -> Bool {
            try await sql.raw(
                """
                SELECT 1 AS found FROM information_schema.columns WHERE table_schema = current_schema()
                AND table_name = \(bind: table) AND column_name = \(bind: column)
                """
            ).first() != nil
        }
        func names(_ query: SQLQueryString) async throws -> [String] {
            try await sql.raw(query).all().map { try $0.decode(column: "name", as: String.self) }
        }
        guard try await has("iam_roles", "id") else { return [] }

        var rules = try await names("SELECT name FROM iam_roles WHERE NOT managed ORDER BY name")
            .map { "the custom role '\($0)'" }
        // The others are copies of policies that block.
        let isRule: SQLQueryString = try await has("iam_guardrails", "policy_id") ? "policy_id IS NULL" : "true"
        rules += try await names("SELECT name FROM iam_guardrails WHERE \(isRule) ORDER BY name")
            .map { "the guardrail '\($0)'" }
        rules += try await names("SELECT name FROM iam_policies ORDER BY name").map { "the custom policy '\($0)'" }
        if try await has("policies", "custom_role_id") {
            rules += try await names("SELECT name FROM policies WHERE custom_role_id IS NOT NULL ORDER BY name")
                .map { "the policy '\($0)', which gives a custom role" }
            // Conditions could ask who has a role, which no longer means anything.
            // One that doesn't parse decided nothing before either.
            for row in try await sql.raw(
                "SELECT name, condition FROM policies WHERE condition IS NOT NULL ORDER BY name"
            ).all() {
                let condition = try row.decode(column: "condition", as: String.self)
                if (try? CedarConditionInspector.reads(attribute: "grants", in: condition)) == true {
                    let name = try row.decode(column: "name", as: String.self)
                    rules.append("the policy '\(name)', whose condition asks who has a role")
                }
            }
        }
        if try await has("oidc_providers", "default_role_id") {
            rules += try await names(
                """
                SELECT name FROM oidc_providers
                WHERE (default_role_id IS NOT NULL AND \(name(of: "default_role_id::text")) IS NULL)
                    OR EXISTS (
                        SELECT 1 FROM jsonb_array_elements(role_mappings::jsonb) AS mapping
                        WHERE mapping ? 'roleID' AND \(name(of: "lower(mapping->>'roleID')")) IS NULL)
                ORDER BY name
                """
            ).map { "the sign-in provider '\($0)', which gives a role that isn't built in" }
        }
        if try await has("organization_invitations", "role_id") {
            rules += try await names(
                """
                SELECT organizations.name || ' for ' || users.username AS name FROM organization_invitations AS invitation
                JOIN organizations ON organizations.id = invitation.organization_id
                JOIN users ON users.id = invitation.user_id
                WHERE invitation.role_id IS NOT NULL AND \(name(of: "invitation.role_id::text")) IS NULL
                ORDER BY 1
                """
            ).map { "the invitation to \($0), which gives a custom role" }
        }
        return rules
    }

    // MARK: - Migration

    func prepare(on database: any Database) async throws {
        try await database.transaction { database in
            let sql = try database.requireSQL()
            // Asked before the first migration too. This is for a rule made since.
            try await requireReady(on: database)

            try await sql.raw("ALTER TABLE oidc_providers ADD COLUMN default_role text").run()
            try await sql.raw(
                "UPDATE oidc_providers SET default_role = \(Self.name(of: "default_role_id::text"))"
            ).run()
            try await sql.raw("ALTER TABLE oidc_providers DROP COLUMN default_role_id").run()
            try await Self.renameRoleInMappings(from: "roleID", to: "role", value: Self.name, on: sql)

            try await sql.raw("ALTER TABLE organization_invitations ADD COLUMN role text").run()
            try await sql.raw(
                "UPDATE organization_invitations SET role = \(Self.name(of: "role_id::text"))"
            ).run()
            try await sql.raw("ALTER TABLE organization_invitations DROP COLUMN role_id").run()

            // One for a role that is gone gives nothing, and never can again.
            try await sql.raw(
                "DELETE FROM role_bindings WHERE policy_id IS NULL AND \(Self.name(of: "role_id::text")) IS NULL"
            ).run()
            try await sql.raw("ALTER TABLE role_bindings DROP COLUMN condition").run()
            try await sql.raw("ALTER TABLE policies DROP COLUMN custom_role_id").run()
            try await sql.raw("ALTER TABLE iam_decision_logs DROP COLUMN skipped_conditioned_bindings").run()
            for table in ["iam_guardrails", "iam_policies", "iam_roles"] {
                try await sql.raw("DROP TABLE \(ident: table)").run()
            }
        }
    }

    private static func renameRoleInMappings(
        from old: String, to new: String, value: (SQLQueryString) -> SQLQueryString, on sql: any SQLDatabase
    ) async throws {
        try await sql.raw(
            """
            UPDATE oidc_providers SET role_mappings = (
                SELECT jsonb_agg(
                    CASE WHEN mapping ? \(literal: old)
                        THEN (mapping - \(literal: old)) || jsonb_build_object(
                            \(literal: new), \(value("lower(mapping->>\(literal: old))")))
                        ELSE mapping END
                    ORDER BY position)::text
                FROM jsonb_array_elements(role_mappings::jsonb) WITH ORDINALITY AS entry (mapping, position))
            WHERE jsonb_array_length(role_mappings::jsonb) > 0
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        try await database.transaction { database in
            let sql = try database.requireSQL()
            for statement in Self.olderTables { try await sql.raw(statement).run() }
            // The version from before fills in what these allow when it starts.
            try await sql.raw(
                """
                INSERT INTO iam_roles
                    (id, name, owner_type, owner_id, cedar_text, actions, managed, created_at, updated_at)
                SELECT (\(Self.id(of: "role")))::uuid, role, 'platform',
                    '00000000-0000-0000-0000-000000000000', '', '{}', true, now(), now()
                FROM unnest(ARRAY['viewer', 'operator', 'editor', 'admin']) AS role
                """
            ).run()

            try await sql.raw("ALTER TABLE iam_decision_logs ADD COLUMN skipped_conditioned_bindings bigint").run()
            try await sql.raw(
                """
                ALTER TABLE policies ADD COLUMN custom_role_id uuid,
                ADD CONSTRAINT ck_policies_custom_role CHECK (
                    custom_role_id IS NULL OR (effect = 'allow' AND cardinality(permissions) = 0))
                """
            ).run()
            try await sql.raw(
                """
                ALTER TABLE role_bindings ADD COLUMN condition text,
                ADD CONSTRAINT ck_role_bindings_condition_unsupported
                    CHECK (condition IS NULL OR policy_id IS NOT NULL)
                """
            ).run()
            try await sql.raw(
                """
                ALTER TABLE organization_invitations
                ADD COLUMN role_id uuid REFERENCES iam_roles(id) ON DELETE CASCADE
                """
            ).run()
            try await sql.raw(
                "UPDATE organization_invitations SET role_id = (\(Self.id(of: "role")))::uuid"
            ).run()
            try await sql.raw("ALTER TABLE organization_invitations DROP COLUMN role").run()

            try await Self.renameRoleInMappings(from: "role", to: "roleID", value: Self.id, on: sql)
            try await sql.raw("ALTER TABLE oidc_providers ADD COLUMN default_role_id uuid").run()
            try await sql.raw(
                "UPDATE oidc_providers SET default_role_id = (\(Self.id(of: "default_role")))::uuid"
            ).run()
            try await sql.raw("ALTER TABLE oidc_providers DROP COLUMN default_role").run()
        }
    }

    private static let olderTables: [SQLQueryString] = [
        """
        CREATE TABLE iam_roles (
            id uuid NOT NULL CONSTRAINT iam_roles_pkey PRIMARY KEY,
            name text NOT NULL CONSTRAINT ck_iam_roles_name_length CHECK (char_length(name) <= 128),
            description text CONSTRAINT ck_iam_roles_description_length CHECK (char_length(description) <= 4096),
            owner_type text NOT NULL,
            owner_id uuid NOT NULL,
            cedar_text text NOT NULL,
            actions text[] NOT NULL,
            managed boolean NOT NULL,
            created_by uuid,
            created_at timestamptz,
            updated_at timestamptz,
            CONSTRAINT "uq:iam_roles.owner_type+iam_roles.owner_id+iam_roles.name" UNIQUE (owner_type, owner_id, name)
        )
        """,
        "CREATE INDEX idx_iam_roles_owner ON iam_roles (owner_type, owner_id)",
        """
        CREATE TABLE iam_policies (
            id uuid NOT NULL CONSTRAINT iam_policies_pkey PRIMARY KEY,
            name text NOT NULL CONSTRAINT ck_iam_policies_name_length CHECK (char_length(name) <= 128),
            description text CONSTRAINT ck_iam_policies_description_length CHECK (char_length(description) <= 4096),
            owner_type text NOT NULL,
            owner_id uuid NOT NULL,
            cedar_text text NOT NULL,
            effect text NOT NULL CONSTRAINT iam_policies_effect_check
                CHECK (effect = ANY (ARRAY['permit'::text, 'forbid'::text])),
            enabled boolean NOT NULL,
            created_by uuid,
            created_at timestamptz,
            updated_at timestamptz,
            CONSTRAINT "uq:iam_policies.owner_type+iam_policies.owner_id+iam_policies.n"
                UNIQUE (owner_type, owner_id, name)
        )
        """,
        "CREATE INDEX idx_iam_policies_owner ON iam_policies (owner_type, owner_id)",
        """
        CREATE TABLE iam_guardrails (
            id uuid NOT NULL CONSTRAINT iam_guardrails_pkey PRIMARY KEY,
            name text NOT NULL CONSTRAINT ck_iam_guardrails_name_length CHECK (char_length(name) <= 128),
            description text CONSTRAINT ck_iam_guardrails_description_length CHECK (char_length(description) <= 4096),
            node_type text NOT NULL,
            node_id uuid NOT NULL,
            effect text NOT NULL CONSTRAINT iam_guardrails_forbid_only CHECK (effect = 'forbid'),
            actions text[] NOT NULL,
            principal_match_kind text NOT NULL,
            principal_match_id uuid,
            resource_match_kind text NOT NULL,
            resource_match_value text,
            enabled boolean NOT NULL,
            created_by uuid,
            created_at timestamptz,
            updated_at timestamptz,
            cedar_text text,
            authored boolean DEFAULT false NOT NULL,
            policy_id uuid CONSTRAINT fk_iam_guardrails_policy REFERENCES policies (id) ON DELETE CASCADE,
            CONSTRAINT "uq:iam_guardrails.node_type+iam_guardrails.node_id+iam_guardrai"
                UNIQUE (node_type, node_id, name)
        )
        """,
        "CREATE INDEX idx_iam_guardrails_node ON iam_guardrails (node_type, node_id)",
        "CREATE INDEX idx_iam_guardrails_policy ON iam_guardrails (policy_id) WHERE policy_id IS NOT NULL",
    ]
}
