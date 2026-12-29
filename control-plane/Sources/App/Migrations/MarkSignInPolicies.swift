import Fluent
import SQLKit

/// Marks the policies that stand for a role from sign-in (#2009).
///
/// A build between policies and this change (#2002) turned those roles into
/// policies without saying where they came from, and sign-in only takes back what
/// it made. What sign-in made itself in that build is marked, but doesn't say
/// which provider keeps it (`SignInPolicies.kept`). An upgrade from a release has none of them: `PolicyLinker` marks each
/// role as it becomes a policy, by the same signs as here
/// (`SignInPolicies.provider(of:)`).
struct MarkSignInPolicies: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            UPDATE policies p SET origin = 'sign_in', origin_ref = upper(provider.id::text)
            FROM role_bindings b
            JOIN users u ON u.id = b.principal_id
            JOIN oidc_providers provider
                ON provider.id = u.oidc_provider_id AND provider.organization_id = b.node_id
            WHERE b.policy_id = p.id AND b.principal_type = 'user' AND b.node_type = 'organization'
                AND (
                    p.origin = 'sign_in' AND p.origin_ref IS NULL
                    OR p.origin = 'manual' AND p.effect = 'allow' AND p.created_by IS NULL AND b.created_by IS NULL
                        -- Whoever changed it has taken it over.
                        AND p.revision = 1 AND p.condition IS NULL
                        AND NOT EXISTS (SELECT 1 FROM role_bindings o WHERE o.policy_id = p.id AND o.id <> b.id)
                        AND provider.groups_claim IS NOT NULL
                        AND (provider.admin_claim_values <> '[]' OR provider.role_mappings <> '[]')
                )
            """
        ).run()
    }

    /// The older build reads the mark as nothing special.
    func revert(on database: any Database) async throws {}
}
