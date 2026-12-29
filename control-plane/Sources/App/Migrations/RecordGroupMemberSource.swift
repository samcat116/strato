import Fluent
import SQLKit

/// Who put a person in a group (#2003): somebody by hand, SCIM, sign-in, or
/// both of these.
///
/// Null means that nobody wrote it down: the row is from before this change, or
/// from a server that isn't updated yet. SCIM and sign-in fill it in when they
/// name the person again.
///
/// A group that was made here and then linked to one at the identity provider is
/// synced from now on, like those that SCIM made. One with machines isn't: a synced
/// group can't have any, and nobody could take them out. Its next change over SCIM
/// is refused until they are (`GroupSCIMHandler.adopt`).
struct RecordGroupMemberSource: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw(
            """
            ALTER TABLE user_groups ADD COLUMN source text
            CONSTRAINT ck_user_groups_source CHECK (source IN ('manual', 'scim', 'sign_in', 'scim_and_sign_in'))
            """
        ).run()
        try await sql.raw(
            """
            UPDATE groups SET scim_provisioned = true
            WHERE NOT scim_provisioned AND EXISTS (
                SELECT 1 FROM scim_external_ids AS linked
                WHERE linked.resource_type = 'Group' AND linked.internal_id = groups.id)
            AND NOT EXISTS (SELECT 1 FROM group_machines WHERE group_machines.group_id = groups.id)
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await sql.raw("ALTER TABLE user_groups DROP COLUMN source").run()
    }
}
