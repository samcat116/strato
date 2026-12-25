import Fluent
import Foundation
import SQLKit
import Vapor

/// Durable cleanup of image bytes whose database rows are gone (STR-369).
///
/// Deleting an artifact or an image used to call the object store once,
/// swallow any error, and remove the row — after which nothing remembered
/// which keys still held bytes. Now the row removal and an
/// `image_object_deletions` intent commit together, the request makes one
/// best-effort attempt, and `sweep` retries whatever is left on every
/// replica's maintenance tick until the store confirms the delete.
///
/// The API contract this gives: a successful delete response means the
/// database rows are gone and the byte removal is durably scheduled. The bytes
/// themselves are usually gone by the time the response is sent, but a
/// failing store only delays their removal; it never loses it.
enum ImageObjectCleanup {
    /// How long after a fetch lease lapses before its key is collected. A
    /// worker never starts publishing after its own lease deadline (see
    /// `ImageImportLease.Timing.publishMarginSeconds`), and this covers a
    /// publish already in flight at that moment.
    static let orphanGraceSeconds = 60

    /// How long a claimed intent stays invisible to other replicas' sweeps.
    /// Longer than any single store call; a sweep that dies mid-attempt only
    /// delays the retry by this much.
    static let claimLeaseSeconds = 300

    /// Intents claimed per sweep pass. The rest wait for the next tick.
    static let batchSize = 32

    /// Attempts after which a still-failing cleanup is logged as an error
    /// rather than a warning. Retrying continues regardless.
    static let escalationAttempts = 5

    /// Backoff before the attempt after `attempts` failures: 30s doubling,
    /// capped at an hour.
    static func backoffSeconds(afterAttempts attempts: Int) -> Int {
        let exponent = min(max(attempts - 1, 0), 7)
        return min(30 * (1 << exponent), 3600)
    }

    /// One recorded intent.
    struct Intent: Decodable, Sendable, Equatable {
        let id: UUID
        let key: String
        let isPrefix: Bool
        let attempts: Int
    }

    // MARK: - Recording intent

    /// Records the intent to delete one artifact's bytes. Run in the same
    /// transaction that deletes the artifact row, before the delete; it
    /// locks the row until that transaction ends.
    ///
    /// When the artifact has a fetch lease the intent waits until that lease
    /// plus `orphanGraceSeconds` has passed, so a worker that was still
    /// writing cannot leave bytes behind after the last attempt. Returns nil
    /// when the row has no stored key.
    static func recordArtifactDeletion(artifactID: UUID, on db: any Database) async throws -> Intent? {
        let sql = try requireSQL(db)
        // Lock the row first and keep the lock through the caller's delete.
        // A recovery claim rewrites `storage_path` under the same lock, so
        // without it the intent could name the key from before a reclaim
        // while the delete removes the row naming the new one.
        try await sql.raw(
            "SELECT id FROM image_artifacts WHERE id = \(bind: artifactID) FOR UPDATE"
        ).run()
        return try await sql.raw(
            """
            INSERT INTO image_object_deletions (id, object_key, is_prefix, next_attempt_at)
            SELECT \(bind: UUID()), artifact.storage_path, false,
                   CASE
                       WHEN artifact.fetch_lease_expires_at IS NULL THEN now()
                       ELSE greatest(now(), artifact.fetch_lease_expires_at)
                            + (\(bind: orphanGraceSeconds) * interval '1 second')
                   END
            FROM image_artifacts AS artifact
            WHERE artifact.id = \(bind: artifactID)
              AND artifact.storage_path <> ''
            RETURNING id, object_key AS "key", is_prefix AS "isPrefix", attempts
            """
        ).first(decoding: Intent.self)
    }

    /// Records the intent to delete every object under an image's prefix.
    /// Run in the same transaction that deletes the image row, before the
    /// delete, so the live fetch leases of its artifacts are still visible.
    static func recordImageDeletion(
        imageID: UUID, prefix: String, on db: any Database
    ) async throws -> Intent {
        let sql = try requireSQL(db)
        // As for one artifact: no claim may start a lease the deadline below
        // would miss while the image's rows are being removed.
        try await sql.raw(
            "SELECT id FROM image_artifacts WHERE image_id = \(bind: imageID) FOR UPDATE"
        ).run()
        guard
            let intent = try await sql.raw(
                """
                INSERT INTO image_object_deletions (id, object_key, is_prefix, next_attempt_at)
                SELECT \(bind: UUID()), \(bind: prefix), true,
                       CASE
                           WHEN max(artifact.fetch_lease_expires_at) IS NULL THEN now()
                           ELSE greatest(now(), max(artifact.fetch_lease_expires_at))
                                + (\(bind: orphanGraceSeconds) * interval '1 second')
                       END
                FROM image_artifacts AS artifact
                WHERE artifact.image_id = \(bind: imageID)
                RETURNING id, object_key AS "key", is_prefix AS "isPrefix", attempts
                """
            ).first(decoding: Intent.self)
        else {
            throw ImageError.storageFailed("Could not record image byte cleanup for \(prefix)")
        }
        return intent
    }

    /// Records the intent to delete a key no row names any more, or everything
    /// under a prefix, no earlier than `delaySeconds` from now.
    static func recordKeyDeletion(
        key: String, isPrefix: Bool = false, delaySeconds: Int, on db: any Database
    ) async throws -> Intent {
        let sql = try requireSQL(db)
        guard
            let intent = try await sql.raw(
                """
                INSERT INTO image_object_deletions (id, object_key, is_prefix, next_attempt_at)
                VALUES (\(bind: UUID()), \(bind: key), \(bind: isPrefix),
                        now() + (\(bind: delaySeconds) * interval '1 second'))
                RETURNING id, object_key AS "key", is_prefix AS "isPrefix", attempts
                """
            ).first(decoding: Intent.self)
        else {
            throw ImageError.storageFailed("Could not record image byte cleanup for \(key)")
        }
        return intent
    }

    /// Settles an intent that was recorded before its key was written, because
    /// a row names the key now. Run in the transaction that writes that row.
    /// False when the intent is due: the bytes may already be gone.
    static func keepObject(of intent: Intent, on db: any Database) async throws -> Bool {
        try await requireSQL(db).raw(
            """
            DELETE FROM image_object_deletions
            WHERE id = \(bind: intent.id) AND next_attempt_at > now() AND claimed_until IS NULL
            RETURNING id
            """
        ).first() != nil
    }

    /// Carries out such an intent early, once nothing writes its key any more.
    static func discardObject(of intent: Intent, app: Application) async {
        do {
            try await requireSQL(app.db).raw(
                "UPDATE image_object_deletions SET next_attempt_at = now() WHERE id = \(bind: intent.id)"
            ).run()
        } catch {
            app.logger.warning(
                "Image byte cleanup could not be brought forward; it runs when it is due: \(error)",
                metadata: ["object_key": .string(intent.key)])
        }
        await attempt([intent], app: app)
    }

    // MARK: - Attempting cleanup

    /// One best-effort attempt for each intent, right after the request that
    /// recorded it. An intent that is not due yet (it follows a live fetch
    /// lease) still gets this attempt, which removes whatever bytes exist now,
    /// but stays recorded for the attempt after the lease.
    static func attempt(_ intents: [Intent], app: Application) async {
        for intent in intents {
            _ = await attempt(intent, store: app.imageObjectStore, db: app.db, logger: app.logger)
        }
    }

    /// Deletes the intent's bytes and settles the intent row. Returns whether
    /// the store confirmed the delete. Never throws: a failure is recorded on
    /// the row for the next attempt.
    @discardableResult
    static func attempt(
        _ intent: Intent, store: any ImageObjectStore, db: any Database, logger: Logger
    ) async -> Bool {
        do {
            if intent.isPrefix {
                try await store.deletePrefix(intent.key)
            } else {
                try await store.delete(key: intent.key)
            }
        } catch {
            await recordFailure(intent, error: error, db: db, logger: logger)
            return false
        }

        do {
            let sql = try requireSQL(db)
            // Only a due intent is finished by a success. One that follows a
            // live fetch lease must run again after it.
            try await sql.raw(
                """
                WITH finished AS (
                    DELETE FROM image_object_deletions
                    WHERE id = \(bind: intent.id)
                      AND next_attempt_at <= now()
                    RETURNING id
                )
                UPDATE image_object_deletions
                SET claimed_until = NULL,
                    updated_at = now()
                WHERE id = \(bind: intent.id)
                  AND NOT EXISTS (SELECT 1 FROM finished)
                """
            ).run()
        } catch {
            // The bytes are gone; the intent survives and the next attempt is
            // an idempotent no-op delete.
            logger.warning(
                "Image byte cleanup succeeded but its intent could not be settled: \(error)",
                metadata: ["object_key": .string(intent.key)])
        }
        return true
    }

    private static func recordFailure(
        _ intent: Intent, error: any Error, db: any Database, logger: Logger
    ) async {
        let attempts = intent.attempts + 1
        let backoff = backoffSeconds(afterAttempts: attempts)
        let metadata: Logger.Metadata = [
            "object_key": .string(intent.key),
            "is_prefix": .stringConvertible(intent.isPrefix),
            "attempts": .stringConvertible(attempts),
            "retry_in_seconds": .stringConvertible(backoff),
        ]
        if attempts >= escalationAttempts {
            logger.error("Image byte cleanup keeps failing: \(error)", metadata: metadata)
        } else {
            logger.warning("Image byte cleanup failed; will retry: \(error)", metadata: metadata)
        }
        do {
            let sql = try requireSQL(db)
            try await sql.raw(
                """
                UPDATE image_object_deletions
                SET attempts = attempts + 1,
                    last_error = \(bind: String(describing: error).prefix(2048).description),
                    claimed_until = NULL,
                    next_attempt_at = greatest(
                        next_attempt_at, now() + (\(bind: backoff) * interval '1 second')),
                    updated_at = now()
                WHERE id = \(bind: intent.id)
                """
            ).run()
        } catch {
            // The intent row is untouched, so the next sweep retries it.
            logger.warning(
                "Could not record an image byte cleanup failure: \(error)",
                metadata: ["object_key": .string(intent.key)])
        }
    }

    // MARK: - Sweep

    /// Claims due intents and attempts each. Every replica runs this; the
    /// `FOR UPDATE SKIP LOCKED` claim with a lease keeps them on disjoint rows.
    /// Returns how many intents were attempted.
    @discardableResult
    static func sweep(app: Application) async -> Int {
        guard let db = app.liveDB else { return 0 }
        do {
            let claimed = try await claimDue(on: db)
            for intent in claimed {
                if Task.isCancelled { break }
                await attempt(intent, store: app.imageObjectStore, db: db, logger: app.logger)
            }
            await recordBacklogTelemetry(on: db)
            return claimed.count
        } catch {
            app.logger.error("Image byte cleanup sweep failed: \(error)")
            return 0
        }
    }

    static func claimDue(on db: any Database) async throws -> [Intent] {
        let sql = try requireSQL(db)
        return try await sql.raw(
            """
            WITH due AS (
                SELECT id
                FROM image_object_deletions
                WHERE next_attempt_at <= now()
                  AND (claimed_until IS NULL OR claimed_until <= now())
                ORDER BY next_attempt_at, id
                LIMIT \(bind: batchSize)
                FOR UPDATE SKIP LOCKED
            )
            UPDATE image_object_deletions AS deletion
            SET claimed_until = now() + (\(bind: claimLeaseSeconds) * interval '1 second'),
                updated_at = now()
            FROM due
            WHERE deletion.id = due.id
            RETURNING deletion.id, deletion.object_key AS "key",
                      deletion.is_prefix AS "isPrefix", deletion.attempts
            """
        ).all(decoding: Intent.self)
    }

    private struct Backlog: Decodable {
        let pending: Int
        let failing: Int
    }

    private static func recordBacklogTelemetry(on db: any Database) async {
        guard let sql = db as? any SQLDatabase,
            let backlog = try? await sql.raw(
                """
                SELECT count(*)::bigint AS pending,
                       count(*) FILTER (WHERE attempts > 0)::bigint AS failing
                FROM image_object_deletions
                """
            ).first(decoding: Backlog.self)
        else { return }
        Telemetry.recordImageObjectDeletionBacklog(pending: backlog.pending, failing: backlog.failing)
    }

    private static func requireSQL(_ db: any Database) throws -> any SQLDatabase {
        guard let sql = db as? any SQLDatabase else {
            throw ImageError.storageFailed("Image byte cleanup requires an SQL database")
        }
        return sql
    }
}
