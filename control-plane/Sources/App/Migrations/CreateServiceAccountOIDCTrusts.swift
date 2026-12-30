import Fluent
import SQLKit

struct CreateServiceAccountOIDCTrusts: AsyncMigration {
    func prepare(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw(
            """
            CREATE TABLE service_account_oidc_trusts (
                id uuid PRIMARY KEY,
                service_account_id uuid NOT NULL REFERENCES service_accounts (id) ON DELETE CASCADE,
                name text NOT NULL CHECK (character_length(name) BETWEEN 1 AND 128),
                issuer text NOT NULL CHECK (character_length(issuer) BETWEEN 1 AND 4096),
                audience text NOT NULL CHECK (character_length(audience) BETWEEN 1 AND 4096),
                subject text NOT NULL CHECK (character_length(subject) BETWEEN 1 AND 4096),
                claims jsonb NOT NULL,
                created_by text NOT NULL,
                created_at timestamptz NOT NULL,
                last_used_at timestamptz,
                UNIQUE (service_account_id, name)
            )
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        let sql = try database.requireSQL()
        try await sql.raw("DROP TABLE service_account_oidc_trusts").run()
    }
}
