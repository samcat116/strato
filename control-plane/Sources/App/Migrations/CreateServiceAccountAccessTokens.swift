import Fluent
import SQLKit

/// Short-lived credentials issued after an outside OIDC identity is verified.
struct CreateServiceAccountAccessTokens: AsyncMigration {
    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw(
            """
            CREATE TABLE service_account_access_tokens (
                id uuid PRIMARY KEY,
                token_hash text NOT NULL UNIQUE,
                service_account_id uuid NOT NULL REFERENCES service_accounts (id) ON DELETE CASCADE,
                trust_id uuid NOT NULL REFERENCES service_account_oidc_trusts (id) ON DELETE CASCADE,
                expires_at timestamptz NOT NULL,
                dpop_key_thumbprint text,
                dpop_server text,
                created_at timestamptz NOT NULL DEFAULT now(),
                CONSTRAINT service_account_access_tokens_lifetime_check
                    CHECK (expires_at > created_at AND expires_at <= created_at + interval '1 hour'),
                CONSTRAINT service_account_access_tokens_dpop_check
                    CHECK ((dpop_key_thumbprint IS NULL) = (dpop_server IS NULL))
            )
            """
        ).run()
        try await sql.raw(
            "ALTER TABLE service_account_oidc_trusts ADD CONSTRAINT service_account_oidc_trusts_account_key UNIQUE (id, service_account_id)"
        ).run()
        try await sql.raw(
            """
            ALTER TABLE service_account_access_tokens
                ADD CONSTRAINT service_account_access_tokens_trust_account_fkey
                FOREIGN KEY (trust_id, service_account_id)
                REFERENCES service_account_oidc_trusts (id, service_account_id) ON DELETE CASCADE
            """
        ).run()
        try await sql.raw(
            "CREATE INDEX service_account_access_tokens_expires_at_idx ON service_account_access_tokens (expires_at)"
        ).run()
        try await database.schema(VMCommandExecution.schema)
            .field("actor_trust_id", .uuid)
            .field("actor_issuer", .string)
            .field("actor_subject", .string)
            .update()
    }

    func revert(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await database.schema(VMCommandExecution.schema)
            .deleteField("actor_subject")
            .deleteField("actor_issuer")
            .deleteField("actor_trust_id")
            .update()
        try await sql.raw("DROP TABLE service_account_access_tokens").run()
        try await sql.raw(
            "ALTER TABLE service_account_oidc_trusts DROP CONSTRAINT service_account_oidc_trusts_account_key"
        ).run()
    }
}
