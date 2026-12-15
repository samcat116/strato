import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Database-held ownership of one URL import (STR-367, STR-368).
///
/// An import used to be owned only by a `Task` in one process, so a restart,
/// a crash, or a second replica left `pending`/`downloading` rows that nothing
/// would ever finish. Now a worker *claims* the artifact row by writing its
/// own token and a lease expiry, renews the expiry while bytes flow, and makes
/// every later write conditional on still holding the token:
///
/// - A lapsed lease means the work has no owner, and any replica's recovery
///   sweep may claim it again, up to `maxAttempts` claims in total.
/// - Deleting or replacing the artifact removes the row, so the old worker's
///   renewal, progress and publication all stop matching and it stands down.
/// - Each claim after the first writes to a fresh object key, so a worker that
///   lost its lease while publishing can only leave bytes at a key the row no
///   longer names; that key is scheduled for collection when it is replaced.
///
/// All lease arithmetic uses PostgreSQL's `now()`, never a replica's clock.
enum ImageImportLease {
    struct Timing: Sendable {
        /// How long a claim or renewal keeps the import owned.
        var leaseSeconds: Int
        /// How often a working fetch renews its lease.
        var renewIntervalSeconds: Double
        /// A worker refuses to start publishing within this much of its own
        /// estimate of the lease end, measured on its monotonic clock from
        /// before the renewal was sent. That estimate is always earlier than
        /// the database's, so a worker has stopped before anyone can reclaim.
        var publishMarginSeconds: Int

        static let standard = Timing(leaseSeconds: 120, renewIntervalSeconds: 30, publishMarginSeconds: 30)
    }

    /// Claims of one import before an interruption is final. Fetch errors are
    /// final at once; this bounds retries of work whose owner went away.
    static let maxAttempts = 5

    /// A never-claimed `pending` import is left to the request that created
    /// it for this long before the recovery sweep dispatches it, so the sweep
    /// does not race the normal hand-off.
    static let unclaimedGraceSeconds = 60

    /// Unfinished imports the recovery sweep dispatches per pass.
    static let recoveryBatchSize = 32

    /// A successful claim: everything the worker needs, read under the claim.
    struct Claim: Sendable {
        let artifactID: UUID
        let imageID: UUID
        let kind: ArtifactKind
        let sourceURL: String
        let expectedChecksum: String?
        /// Where this claim writes its bytes. Unique to the claim.
        let storagePath: String
        /// 1 for the first claim.
        let attempt: Int
        let token: UUID
    }

    private struct ClaimableRow: Decodable {
        let id: UUID
        let imageID: UUID
        let projectID: UUID
        let kind: String
        let filename: String
        let sourceURL: String
        let expectedChecksum: String?
        let storagePath: String
        let fetchAttempts: Int
    }

    /// Claims the import if it is unfinished, unowned (no lease, or a lapsed
    /// one) and under the attempt limit. Returns nil otherwise, including when
    /// another worker is claiming it at this moment.
    static func claim(
        artifactID: UUID, token: UUID, timing: Timing, on db: any Database
    ) async throws -> Claim? {
        try await db.transaction { db in
            let sql = try requireSQL(db)
            guard
                let row = try await sql.raw(
                    """
                    SELECT artifact.id,
                           artifact.image_id AS "imageID",
                           image.project_id AS "projectID",
                           artifact.kind,
                           artifact.filename,
                           artifact.source_url AS "sourceURL",
                           artifact.expected_checksum AS "expectedChecksum",
                           artifact.storage_path AS "storagePath",
                           artifact.fetch_attempts AS "fetchAttempts"
                    FROM image_artifacts AS artifact
                    JOIN images AS image ON image.id = artifact.image_id
                    WHERE artifact.id = \(bind: artifactID)
                      AND artifact.status IN ('pending', 'downloading')
                      AND artifact.source_url IS NOT NULL
                      AND (artifact.fetch_lease_expires_at IS NULL
                           OR artifact.fetch_lease_expires_at <= now())
                      AND artifact.fetch_attempts < \(bind: maxAttempts)
                    FOR UPDATE OF artifact SKIP LOCKED
                    """
                ).first(decoding: ClaimableRow.self),
                let kind = ArtifactKind(rawValue: row.kind)
            else { return nil }

            // The first claim writes where the row was created to point, which
            // no worker has written before. Every later claim follows a worker
            // that may have published there, so it takes a fresh key and the
            // old one is collected once that worker can no longer be writing.
            var storagePath = row.storagePath
            if row.fetchAttempts > 0 || storagePath.isEmpty {
                storagePath = ImageObjectKey.artifact(
                    projectId: row.projectID, imageId: row.imageID,
                    kind: kind.protocolValue, objectId: token, filename: row.filename)
                if !row.storagePath.isEmpty {
                    _ = try await ImageObjectCleanup.recordKeyDeletion(
                        key: row.storagePath, delaySeconds: ImageObjectCleanup.orphanGraceSeconds, on: db)
                }
            }

            try await sql.raw(
                """
                UPDATE image_artifacts
                SET status = 'downloading',
                    download_progress = 0,
                    error_message = NULL,
                    fetch_attempts = fetch_attempts + 1,
                    fetch_lease_token = \(bind: token),
                    fetch_lease_expires_at = now() + (\(bind: timing.leaseSeconds) * interval '1 second'),
                    storage_path = \(bind: storagePath),
                    updated_at = now()
                WHERE id = \(bind: artifactID)
                """
            ).run()

            return Claim(
                artifactID: row.id,
                imageID: row.imageID,
                kind: kind,
                sourceURL: row.sourceURL,
                expectedChecksum: row.expectedChecksum,
                storagePath: storagePath,
                attempt: row.fetchAttempts + 1,
                token: token)
        }
    }

    /// Extends the lease. False means the claim is gone: the artifact was
    /// deleted or replaced, or its lease lapsed and someone reclaimed it.
    static func renew(_ claim: Claim, timing: Timing, on db: any Database) async throws -> Bool {
        try await updateHeld(
            claim, on: db,
            set: "fetch_lease_expires_at = now() + (\(timing.leaseSeconds) * interval '1 second')")
    }

    /// Records download progress if the claim is still held.
    static func recordProgress(_ claim: Claim, progress: Int, on db: any Database) async throws -> Bool {
        try await updateHeld(claim, on: db, set: "download_progress = \(max(0, min(progress, 99)))")
    }

    /// The fenced publication: the row becomes `ready` with these facts only if
    /// this claim still owns it and still names the key it wrote.
    static func publishReady(
        _ claim: Claim,
        size: Int64,
        checksum: String,
        format: ImageFormat?,
        virtualSize: Int64?,
        on db: any Database
    ) async throws -> Bool {
        let sql = try requireSQL(db)
        return try await sql.raw(
            """
            UPDATE image_artifacts
            SET status = 'ready',
                size = \(bind: size),
                checksum = \(bind: checksum),
                format = \(bind: format?.rawValue),
                virtual_size = \(bind: virtualSize),
                download_progress = 100,
                error_message = NULL,
                fetch_lease_token = NULL,
                fetch_lease_expires_at = NULL,
                updated_at = now()
            WHERE id = \(bind: claim.artifactID)
              AND status = 'downloading'
              AND fetch_lease_token = \(bind: claim.token)
              AND storage_path = \(bind: claim.storagePath)
            RETURNING id
            """
        ).first() != nil
    }

    /// A terminal failure: the import will not be retried.
    static func fail(_ claim: Claim, message: String, on db: any Database) async throws -> Bool {
        let sql = try requireSQL(db)
        return try await sql.raw(
            """
            UPDATE image_artifacts
            SET status = 'error',
                error_message = \(bind: String(message.prefix(2048))),
                fetch_lease_token = NULL,
                fetch_lease_expires_at = NULL,
                updated_at = now()
            WHERE id = \(bind: claim.artifactID)
              AND status = 'downloading'
              AND fetch_lease_token = \(bind: claim.token)
            RETURNING id
            """
        ).first() != nil
    }

    /// Gives the import back unfinished, for another claim to pick up — used
    /// when this worker stops for reasons that say nothing about the import
    /// itself (shutdown, a lost database connection).
    static func release(_ claim: Claim, on db: any Database) async throws -> Bool {
        let sql = try requireSQL(db)
        return try await sql.raw(
            """
            UPDATE image_artifacts
            SET status = 'pending',
                fetch_lease_token = NULL,
                fetch_lease_expires_at = NULL,
                updated_at = now()
            WHERE id = \(bind: claim.artifactID)
              AND status = 'downloading'
              AND fetch_lease_token = \(bind: claim.token)
            RETURNING id
            """
        ).first() != nil
    }

    private static func updateHeld(
        _ claim: Claim, on db: any Database, set assignment: String
    ) async throws -> Bool {
        let sql = try requireSQL(db)
        return try await sql.raw(
            """
            UPDATE image_artifacts
            SET \(unsafeRaw: assignment),
                updated_at = now()
            WHERE id = \(bind: claim.artifactID)
              AND status = 'downloading'
              AND fetch_lease_token = \(bind: claim.token)
            RETURNING id
            """
        ).first() != nil
    }

    // MARK: - Recovery

    private struct AbandonedRow: Decodable {
        let id: UUID
        let imageID: UUID
    }

    /// One recovery pass, run from every replica's maintenance tick: fails
    /// imports that have been interrupted `maxAttempts` times, then hands every
    /// other unowned unfinished import to the fetch service. Dispatch is only a
    /// hint; the claim decides, so replicas racing on one row is harmless.
    @discardableResult
    static func recoverAbandoned(app: Application) async -> (resumed: Int, abandoned: Int) {
        guard let db = app.liveDB else { return (0, 0) }
        do {
            let sql = try requireSQL(db)
            let exhausted = try await sql.raw(
                """
                UPDATE image_artifacts
                SET status = 'error',
                    error_message = 'Import was interrupted '
                        || fetch_attempts::text
                        || ' times without completing; fetch the artifact again to retry',
                    fetch_lease_token = NULL,
                    fetch_lease_expires_at = NULL,
                    updated_at = now()
                WHERE status IN ('pending', 'downloading')
                  AND source_url IS NOT NULL
                  AND fetch_attempts >= \(bind: maxAttempts)
                  AND (fetch_lease_expires_at IS NULL OR fetch_lease_expires_at <= now())
                RETURNING id, image_id AS "imageID"
                """
            ).all(decoding: AbandonedRow.self)
            for row in exhausted {
                app.logger.warning(
                    "URL image import abandoned after repeated interruptions",
                    metadata: [
                        "artifact_id": .string(row.id.uuidString),
                        "image_id": .string(row.imageID.uuidString),
                    ])
            }
            for imageID in Set(exhausted.map(\.imageID)) {
                try await Image.find(imageID, on: db)?.recomputeStatus(on: db)
            }

            let candidates = try await sql.raw(
                """
                SELECT id, image_id AS "imageID"
                FROM image_artifacts
                WHERE status IN ('pending', 'downloading')
                  AND source_url IS NOT NULL
                  AND fetch_attempts < \(bind: maxAttempts)
                  AND (
                      fetch_lease_expires_at <= now()
                      OR (fetch_lease_expires_at IS NULL
                          AND coalesce(updated_at, created_at, '-infinity')
                              <= now() - (\(bind: unclaimedGraceSeconds) * interval '1 second'))
                  )
                ORDER BY coalesce(fetch_lease_expires_at, updated_at, created_at), id
                LIMIT \(bind: recoveryBatchSize)
                """
            ).all(decoding: AbandonedRow.self)
            for row in candidates {
                app.logger.info(
                    "Resuming an interrupted URL image import",
                    metadata: [
                        "artifact_id": .string(row.id.uuidString),
                        "image_id": .string(row.imageID.uuidString),
                    ])
                try await app.imageFetchService.startArtifactFetch(artifactId: row.id)
            }

            Telemetry.imageImportsRecovered(outcome: "resumed", count: candidates.count)
            Telemetry.imageImportsRecovered(outcome: "abandoned", count: exhausted.count)
            return (candidates.count, exhausted.count)
        } catch {
            app.logger.error("URL image import recovery sweep failed: \(error)")
            return (0, 0)
        }
    }

    private static func requireSQL(_ db: any Database) throws -> any SQLDatabase {
        guard let sql = db as? any SQLDatabase else {
            throw ImageError.storageFailed("Image import leases require an SQL database")
        }
        return sql
    }
}

/// Keeps one fetch's lease alive and decides whether it may still publish.
///
/// The keeper tracks a local deadline on the monotonic clock: the lease length
/// minus `publishMarginSeconds`, counted from *before* the request that set
/// the lease was sent. The database's expiry is always later than that, so a
/// worker that respects the local deadline has stopped before any other
/// worker can claim the import.
actor ImageImportLeaseKeeper {
    private let claim: ImageImportLease.Claim
    private let timing: ImageImportLease.Timing
    private let db: any Database
    private let logger: Logger
    private var deadline: ContinuousClock.Instant

    init(
        claim: ImageImportLease.Claim,
        timing: ImageImportLease.Timing,
        db: any Database,
        logger: Logger,
        claimedAt: ContinuousClock.Instant
    ) {
        self.claim = claim
        self.timing = timing
        self.db = db
        self.logger = logger
        self.deadline = claimedAt.advanced(by: Self.window(timing))
    }

    private static func window(_ timing: ImageImportLease.Timing) -> Duration {
        .seconds(max(timing.leaseSeconds - timing.publishMarginSeconds, 0))
    }

    var isWithinDeadline: Bool { ContinuousClock.now < deadline }

    /// Renews once. Throws `ImageImportLeaseLost` when the row says the claim
    /// is gone. A database error is tolerated while the local deadline holds,
    /// and becomes `ImageImportInterrupted` once it does not.
    func renew() async throws {
        let sentAt = ContinuousClock.now
        let held: Bool
        do {
            held = try await ImageImportLease.renew(claim, timing: timing, on: db)
        } catch {
            logger.warning(
                "Could not renew an image import lease: \(error)",
                metadata: ["artifact_id": .string(claim.artifactID.uuidString)])
            guard isWithinDeadline else { throw ImageImportInterrupted() }
            return
        }
        guard held else { throw ImageImportLeaseLost() }
        deadline = sentAt.advanced(by: Self.window(timing))
    }

    /// The fence before bytes become visible at the claim's key: a fresh,
    /// successful renewal, with the local deadline still ahead.
    func confirmBeforePublish() async throws {
        let sentAt = ContinuousClock.now
        let held: Bool
        do {
            held = try await ImageImportLease.renew(claim, timing: timing, on: db)
        } catch {
            throw ImageImportInterrupted()
        }
        guard held else { throw ImageImportLeaseLost() }
        deadline = sentAt.advanced(by: Self.window(timing))
        guard isWithinDeadline else { throw ImageImportLeaseLost() }
    }

    /// Runs `body` while renewing the lease in the background. A lost lease
    /// cancels `body` and is rethrown as `ImageImportLeaseLost`.
    nonisolated func whileRenewing<T: Sendable>(
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let interval = timing.renewIntervalSeconds
        return try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await body() }
            group.addTask {
                // Cancellation only ever means `body` is done or the whole
                // fetch is being stopped; either way `body` reports it.
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(interval))
                    } catch {
                        return nil
                    }
                    try await self.renew()
                }
                return nil
            }
            defer { group.cancelAll() }
            while let result = try await group.next() {
                if let result { return result }
            }
            throw CancellationError()
        }
    }
}
