import Fluent
import SQLKit

/// Who put a person in a group (#2003): somebody by hand, SCIM, sign-in, or
/// both of these.
///
/// Null means that nobody wrote it down: the row is from before this change, or
/// from a server that isn't updated yet. SCIM and sign-in fill it in when they
/// name the person again.
struct RecordGroupMemberSource: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            ALTER TABLE user_groups ADD COLUMN source text
            CONSTRAINT ck_user_groups_source CHECK (source IN ('manual', 'scim', 'sign_in', 'scim_and_sign_in'))
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE user_groups DROP COLUMN source").run()
    }
}
