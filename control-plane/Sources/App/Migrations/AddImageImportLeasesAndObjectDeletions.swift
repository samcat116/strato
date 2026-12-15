import Fluent
import SQLKit

/// Durable ownership for URL image imports and durable intent for image byte
/// cleanup (STR-367, STR-368, STR-369).
///
/// `image_artifacts` gains a fetch lease: a worker claims a pending or
/// abandoned import by writing its own token and an expiry, renews the expiry
/// while bytes flow, and every later write it makes is conditional on still
/// holding that token. A lapsed lease is how another replica, or this one
/// after a restart, knows the work has no owner. `fetch_attempts` bounds how
/// many times an interrupted import is retried.
///
/// `image_object_deletions` is the outbox for object-store cleanup. A row is
/// written in the same transaction that removes the database row owning the
/// bytes, and is only removed once the store has confirmed the delete, so a
/// failed or interrupted cleanup is retried rather than forgotten.
struct AddImageImportLeasesAndObjectDeletions: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else {
            preconditionFailure("AddImageImportLeasesAndObjectDeletions requires SQLKit")
        }
        try await sql.raw(
            """
            ALTER TABLE image_artifacts
            ADD COLUMN fetch_attempts bigint DEFAULT 0 NOT NULL,
            ADD COLUMN fetch_lease_token uuid,
            ADD COLUMN fetch_lease_expires_at timestamp with time zone
            """
        ).run()
        // The recovery sweep only ever looks at unfinished URL imports, which
        // are a vanishing fraction of the table once imports settle.
        try await sql.raw(
            """
            CREATE INDEX idx_image_artifacts_unfinished_imports
            ON image_artifacts (fetch_lease_expires_at, updated_at)
            WHERE status IN ('pending', 'downloading') AND source_url IS NOT NULL
            """
        ).run()
        try await sql.raw(
            """
            CREATE TABLE image_object_deletions (
                id uuid PRIMARY KEY,
                object_key text NOT NULL,
                is_prefix boolean NOT NULL,
                attempts bigint DEFAULT 0 NOT NULL,
                next_attempt_at timestamp with time zone NOT NULL,
                claimed_until timestamp with time zone,
                last_error text,
                created_at timestamp with time zone DEFAULT now() NOT NULL,
                updated_at timestamp with time zone DEFAULT now() NOT NULL,
                CONSTRAINT ck_image_object_deletions_key_not_empty CHECK (char_length(object_key) > 0)
            )
            """
        ).run()
        try await sql.raw(
            """
            CREATE INDEX idx_image_object_deletions_due
            ON image_object_deletions (next_attempt_at, id)
            """
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else {
            preconditionFailure("AddImageImportLeasesAndObjectDeletions requires SQLKit")
        }
        try await sql.raw("DROP TABLE IF EXISTS image_object_deletions").run()
        try await sql.raw("DROP INDEX IF EXISTS idx_image_artifacts_unfinished_imports").run()
        try await sql.raw(
            """
            ALTER TABLE image_artifacts
            DROP COLUMN IF EXISTS fetch_lease_expires_at,
            DROP COLUMN IF EXISTS fetch_lease_token,
            DROP COLUMN IF EXISTS fetch_attempts
            """
        ).run()
    }
}
