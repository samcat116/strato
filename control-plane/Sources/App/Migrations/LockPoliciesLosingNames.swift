import Fluent
import SQLKit

/// Two transactions that each remove one of a policy's last two names didn't see
/// each other, so both kept the policy, and it stayed with nobody in it. The
/// triggers of `CreatePolicies` now lock the policy before they look (#2002).
struct LockPoliciesLosingNames: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }

        // Each statement of a function sees what was committed before it began,
        // so the DELETE sees what the transaction it waited for has removed.
        try await sql.raw(
            """
            CREATE OR REPLACE FUNCTION delete_policies_without_bindings() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                PERFORM 1 FROM policies p
                WHERE p.id IN (SELECT policy_id FROM removed WHERE policy_id IS NOT NULL)
                ORDER BY p.id FOR UPDATE;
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
            CREATE OR REPLACE FUNCTION delete_policies_without_entries() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                PERFORM 1 FROM policies p
                WHERE p.id IN (SELECT policy_id FROM removed)
                ORDER BY p.id FOR UPDATE;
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
    }

    /// Older servers run on the locking functions just as well, and
    /// `CreatePolicies` drops them.
    func revert(on database: any Database) async throws {}
}
