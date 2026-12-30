import Fluent
import SQLKit

/// How a sign-in provider wants to see Strato's client secret (#2200). Null until its
/// discovery document is read again.
struct AddOIDCTokenEndpointAuthMethods: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.requireSQL()
            .raw("ALTER TABLE oidc_providers ADD COLUMN token_endpoint_auth_methods text").run()
    }

    func revert(on database: any Database) async throws {
        try await database.requireSQL()
            .raw("ALTER TABLE oidc_providers DROP COLUMN token_endpoint_auth_methods").run()
    }
}
