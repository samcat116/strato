import Fluent
import SQLKit

/// Membership and external IDs are mutable. Neither proves which organization
/// created an existing account, so legacy SCIM ownership stays unknown.
struct AddIdentityOwnershipAndInvitations: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            ALTER TABLE users ADD COLUMN scim_organization_id uuid
                REFERENCES organizations(id) ON DELETE SET NULL
            """
        ).run()
        // An old email link may already have issued a session. Preserve the
        // link for review, but invalidate those accounts' browser sessions.
        // A rollback must never restore revoked sessions.
        try await sql.raw(
            """
            UPDATE users SET session_epoch = session_epoch + 1
            WHERE source <> 'oidc' AND oidc_subject IS NOT NULL
            """
        ).run()
        try await sql.raw(
            """
            CREATE TABLE organization_invitations (
                id uuid PRIMARY KEY,
                user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
                invited_by uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                role_id uuid REFERENCES iam_roles(id) ON DELETE CASCADE,
                expires_at timestamptz NOT NULL,
                UNIQUE (user_id, organization_id)
            )
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("DROP TABLE organization_invitations").run()
        try await sql.raw("ALTER TABLE users DROP COLUMN scim_organization_id").run()
    }
}
