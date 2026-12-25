import Fluent
import Foundation
import NIOConcurrencyHelpers
import SQLKit
import StratoShared
import Vapor

/// Copies of volume snapshots in object storage (STR-12, ADR 0021).
///
/// An export is one row and a list of files, each written once under a key of
/// its own. It holds either the whole snapshot or, in a Ceph pool, only what
/// changed since an earlier exported one, its base. An agent uploads all files
/// under an attempt ID and then closes the attempt. Until then the export
/// doesn't count, and a new attempt replaces the files of a cut-short one.
///
/// The recorded files of an export always belong to one attempt and are
/// numbered without gaps, so an agent can't make the store hold more than one
/// export of the volume's size, however it uploads.
///
/// Every change of an export that is not complete takes its snapshot's row lock.
enum VolumeSnapshotExportService {
    /// How many layers a volume may have to be put together from. After that
    /// comes a whole snapshot again, so that restoring stays bounded and old
    /// layers can go some day.
    static let maximumChainLength = 14

    /// How much longer than the volume all files of an attempt may be, for the
    /// headers around small pieces of data.
    static func maximumBytes(volumeSize: Int64) -> Int64 {
        let (sum, overflow) = volumeSize.addingReportingOverflow(volumeSize / 8 + (16 << 20))
        return overflow ? .max : sum
    }

    /// Agents cut files at 256 MiB, and only the last one is smaller. This
    /// leaves room for much smaller ones, but not for millions of rows.
    static func maximumPartCount(volumeSize: Int64) -> Int {
        Int(maximumBytes(volumeSize: volumeSize) / (16 << 20)) + 1
    }

    /// After this long a file that was never recorded is deleted from the store,
    /// for example because the control plane stopped while receiving it. Agents
    /// give up on one upload after 12 hours.
    static let unrecordedFileSeconds = 13 * 3600

    static func objectPrefix(projectID: UUID, exportID: UUID) -> String {
        "volume-snapshots/\(projectID)/\(exportID)"
    }

    static func objectKey(projectID: UUID, exportID: UUID, objectID: UUID) -> String {
        "\(objectPrefix(projectID: projectID, exportID: exportID))/\(objectID)"
    }

    // MARK: - Asking for an export

    /// Records that this snapshot should be exported. Call under its row lock.
    ///
    /// A repeated request keeps the base, because an upload that compares with
    /// it may be running.
    static func request(
        _ snapshot: VolumeSnapshot, in project: Project, incremental: Bool, on db: any Database
    ) async throws {
        let snapshotID = try snapshot.requireID()
        let sql = try sql(db)
        snapshot.exportDesired = true
        let existing = try await sql.raw(
            "SELECT id FROM volume_snapshot_exports WHERE snapshot_id = \(bind: snapshotID)"
        ).first()
        guard existing == nil else { return }

        // The size of an incremental export is known only when it is complete.
        try await QuotaEnforcementService.reserveSnapshotStorage(
            for: project, environment: snapshot.environment, size: snapshot.size, on: db)
        struct Base: Decodable {
            let id: UUID
            let chain_length: Int
        }
        var base: Base?
        if incremental {
            base = try await sql.raw(
                """
                SELECT export.id, export.chain_length
                FROM volume_snapshot_exports AS export
                JOIN volume_snapshots AS snapshot ON snapshot.id = export.snapshot_id
                WHERE snapshot.volume_id = \(bind: snapshot.$volume.id)
                  AND snapshot.id <> \(bind: snapshotID)
                  AND snapshot.desired_status = 'Present'
                  AND snapshot.created_at <=
                      (SELECT created_at FROM volume_snapshots WHERE id = \(bind: snapshotID))
                  AND export.completed_at IS NOT NULL
                ORDER BY snapshot.created_at DESC
                LIMIT 1
                """
            ).first(decoding: Base.self)
        }
        if let length = base?.chain_length, length >= maximumChainLength { base = nil }
        try await sql.raw(
            """
            INSERT INTO volume_snapshot_exports
                (id, snapshot_id, project_id, environment, base_export_id, chain_length, volume_size)
            VALUES (\(bind: UUID()), \(bind: snapshotID), \(bind: snapshot.$project.id),
                    \(bind: snapshot.environment), \(bind: base?.id),
                    \(bind: (base?.chain_length ?? 0) + 1), \(bind: snapshot.size))
            """
        ).run()
    }

    /// The snapshots that these unfinished exports may be compared with. A
    /// snapshot without one is exported whole.
    static func bases(for snapshotIDs: [UUID], on db: any Database) async throws -> [UUID: UUID] {
        guard !snapshotIDs.isEmpty else { return [:] }
        struct Row: Decodable {
            let snapshot_id: UUID
            let base_id: UUID
        }
        let rows = try await sql(db).raw(
            """
            SELECT export.snapshot_id, base.snapshot_id AS base_id
            FROM volume_snapshot_exports AS export
            JOIN volume_snapshot_exports AS base ON base.id = export.base_export_id
            WHERE export.snapshot_id = ANY(\(bind: snapshotIDs)) AND base.snapshot_id IS NOT NULL
            """
        ).all(decoding: Row.self)
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.snapshot_id, $0.base_id) })
    }

    // MARK: - Receiving an export

    /// An export that an agent may upload to now.
    struct Upload: Decodable, Sendable {
        let id: UUID
        let project_id: UUID
        let environment: String
        let volume_size: Int64
        let base_export_id: UUID?
    }

    struct StoredPart: Sendable {
        let attemptID: UUID
        let number: Int
        let objectID: UUID
        /// Deletes the file unless it gets recorded.
        let cleanup: ImageObjectCleanup.Intent
        let sizeBytes: Int64
        let sha256: String
    }

    /// Nil when the snapshot is on another agent, should not be exported (any
    /// more) or already is. Deleting a snapshot stops its upload this way.
    /// Inside a transaction, `locking` keeps the answer true until its end.
    static func upload(
        snapshotID: UUID, agentID: String, locking: Bool = false, on db: any Database
    ) async throws -> Upload? {
        let lock: SQLQueryString = locking ? "FOR UPDATE OF snapshot" : ""
        return try await sql(db).raw(
            """
            SELECT export.id, export.project_id, export.environment, export.volume_size, export.base_export_id
            FROM volume_snapshots AS snapshot
            JOIN volume_snapshot_exports AS export ON export.snapshot_id = snapshot.id
            WHERE snapshot.id = \(bind: snapshotID) AND snapshot.agent_id = \(bind: agentID)
              AND snapshot.desired_status = 'Present' AND snapshot.export_desired
              AND export.completed_at IS NULL
            \(lock)
            """
        ).first(decoding: Upload.self)
    }

    /// What an agent may upload now.
    struct AdmittedPart: Sendable {
        let objectID: UUID
        /// Names the key to store the file under, and deletes the file unless it
        /// gets recorded.
        let cleanup: ImageObjectCleanup.Intent
        let maximumBytes: Int64
        /// The files that this one replaces. They are no longer recorded.
        let replaced: [ImageObjectCleanup.Intent]
    }

    /// Makes room for a file before any of it is stored. Nil when the export no
    /// longer takes files.
    static func admitPart(
        _ number: Int, attemptID: UUID, snapshotID: UUID, agentID: String, on db: any Database
    ) async throws -> AdmittedPart? {
        try await db.transaction { db in
            guard
                let upload = try await upload(
                    snapshotID: snapshotID, agentID: agentID, locking: true, on: db)
            else { return nil }
            let room = try await makeRoom(for: number, attemptID: attemptID, in: upload, on: db)
            let objectID = UUID()
            let cleanup = try await ImageObjectCleanup.recordKeyDeletion(
                key: objectKey(projectID: upload.project_id, exportID: upload.id, objectID: objectID),
                delaySeconds: unrecordedFileSeconds, on: db)
            return AdmittedPart(
                objectID: objectID, cleanup: cleanup, maximumBytes: room.bytes, replaced: room.replaced)
        }
    }

    /// Records a file that is in the store, and returns what it replaces. Nil
    /// when the export no longer takes it. The caller discards the file then, or
    /// after an error.
    static func record(
        _ part: StoredPart, snapshotID: UUID, agentID: String, on db: any Database
    ) async throws -> [ImageObjectCleanup.Intent]? {
        try await db.transaction { db in
            guard
                let upload = try await upload(
                    snapshotID: snapshotID, agentID: agentID, locking: true, on: db)
            else { return nil }
            // Checked again, because another replica may have taken a file since.
            let room = try await makeRoom(for: part.number, attemptID: part.attemptID, in: upload, on: db)
            guard part.sizeBytes <= room.bytes else { throw tooLarge }
            guard try await ImageObjectCleanup.keepObject(of: part.cleanup, on: db) else {
                throw Abort(.requestTimeout, reason: "The upload took too long")
            }
            try await sql(db).raw(
                """
                INSERT INTO volume_snapshot_export_parts
                    (export_id, attempt_id, number, object_id, size_bytes, sha256)
                VALUES (\(bind: upload.id), \(bind: part.attemptID), \(bind: part.number),
                        \(bind: part.objectID), \(bind: part.sizeBytes), \(bind: part.sha256))
                """
            ).run()
            // An export of a large volume may take many hours. It is late only
            // when no file has arrived for as long as a whole one may take.
            try await extendDeadline(in: "volume_snapshots", id: snapshotID, on: db)
            return room.replaced
        }
    }

    /// Removes the recorded files that a file replaces: those of every other
    /// attempt, and in its own the one it repeats with everything after it.
    /// Call under the snapshot's row lock.
    private static func makeRoom(
        for number: Int, attemptID: UUID, in upload: Upload, on db: any Database
    ) async throws -> (bytes: Int64, replaced: [ImageObjectCleanup.Intent]) {
        guard number < maximumPartCount(volumeSize: upload.volume_size) else { throw tooLarge }
        let sql = try sql(db)
        if number > 0 {
            // Only the first file starts an attempt.
            let previous = try await sql.raw(
                """
                SELECT number FROM volume_snapshot_export_parts
                WHERE export_id = \(bind: upload.id) AND attempt_id = \(bind: attemptID)
                  AND number = \(bind: number - 1)
                """
            ).first()
            guard previous != nil else {
                throw Abort(.conflict, reason: "The file before this one has not been uploaded in this attempt")
            }
        }
        struct Removed: Decodable { let object_id: UUID }
        let removed = try await sql.raw(
            """
            DELETE FROM volume_snapshot_export_parts
            WHERE export_id = \(bind: upload.id) AND (attempt_id <> \(bind: attemptID) OR number >= \(bind: number))
            RETURNING object_id
            """
        ).all(decoding: Removed.self)
        var replaced: [ImageObjectCleanup.Intent] = []
        for row in removed {
            replaced.append(
                try await ImageObjectCleanup.recordKeyDeletion(
                    key: objectKey(projectID: upload.project_id, exportID: upload.id, objectID: row.object_id),
                    delaySeconds: 0, on: db))
        }
        struct Total: Decodable { let bytes: Int64 }
        let kept = try await sql.raw(
            """
            SELECT COALESCE(SUM(size_bytes), 0)::bigint AS bytes FROM volume_snapshot_export_parts
            WHERE export_id = \(bind: upload.id)
            """
        ).first(decoding: Total.self)
        let room = maximumBytes(volumeSize: upload.volume_size) - (kept?.bytes ?? 0)
        guard room > 0 else { throw tooLarge }
        return (room, replaced)
    }

    /// Makes an uploaded attempt the snapshot's export. Repeating it is allowed,
    /// because the agent may not have heard the first answer.
    static func complete(
        _ attempt: ExportedSnapshotAttempt, id attemptID: UUID, snapshotID: UUID, agentID: String,
        on db: any Database
    ) async throws {
        let completed = try await db.transaction { db -> Upload? in
            let sql = try sql(db)
            guard
                let upload = try await upload(
                    snapshotID: snapshotID, agentID: agentID, locking: true, on: db)
            else {
                let finished = try await sql.raw(
                    """
                    SELECT id FROM volume_snapshot_exports
                    WHERE snapshot_id = \(bind: snapshotID) AND attempt_id = \(bind: attemptID)
                    """
                ).first()
                guard finished != nil else { throw notWanted }
                return nil
            }
            guard !attempt.incremental || upload.base_export_id != nil else {
                throw Abort(.conflict, reason: "This export has no base to be incremental to")
            }
            struct Received: Decodable {
                let parts: Int
                let last: Int?
                let bytes: Int64
            }
            let received = try await sql.raw(
                """
                SELECT count(*)::bigint AS parts, max(number) AS last,
                       COALESCE(SUM(size_bytes), 0)::bigint AS bytes
                FROM volume_snapshot_export_parts
                WHERE export_id = \(bind: upload.id) AND attempt_id = \(bind: attemptID)
                """
            ).first(decoding: Received.self)
            guard let received, attempt.partCount > 0, received.parts == attempt.partCount,
                received.last == attempt.partCount - 1
            else {
                throw Abort(.conflict, reason: "Files of this export are missing")
            }
            let whole: SQLQueryString = attempt.incremental ? "" : ", base_export_id = NULL, chain_length = 1"
            try await sql.raw(
                """
                UPDATE volume_snapshot_exports
                SET attempt_id = \(bind: attemptID), stored_bytes = \(bind: received.bytes),
                    completed_at = now()\(whole)
                WHERE id = \(bind: upload.id)
                """
            ).run()
            try await sql.raw(
                "UPDATE volume_snapshots SET exported_at = now() WHERE id = \(bind: snapshotID)"
            ).run()
            return upload
        }
        // The files are usually much smaller than what was reserved for them.
        if let completed {
            try await QuotaEnforcementService.releaseWorkload(
                projectID: completed.project_id, environment: completed.environment, on: db)
        }
    }

    static let notWanted = Abort(.notFound, reason: "No export of this snapshot is wanted from this agent")
    private static let tooLarge = Abort(.payloadTooLarge, reason: "The export is larger than its volume can be")

    // MARK: - Reading an export

    struct SourcePart: Decodable, Sendable {
        let export_id: UUID
        let project_id: UUID
        let object_id: UUID
        let size_bytes: Int64
        let sha256: String

        var key: String {
            VolumeSnapshotExportService.objectKey(
                projectID: project_id, exportID: export_id, objectID: object_id)
        }
    }

    /// The export that a volume placed on this agent still has to be made from.
    static func source(ofVolume volumeID: UUID, agentID: String, on db: any Database) async throws -> UUID? {
        guard
            let volume = try await Volume.query(on: db)
                .filter(\.$id == volumeID).filter(\.$desiredStatus == .present).first(),
            let exportID = volume.sourceExportID
        else { return nil }
        if volume.reconcilerAgentId == agentID { return exportID }
        let replicas = try await VolumeReplica.query(on: db)
            .filter(\.$volume.$id == volumeID).filter(\.$agentId == agentID).count()
        return replicas > 0 ? exportID : nil
    }

    /// The files of an export and of everything it is based on, in the order in
    /// which they have to be applied.
    static func parts(of exportID: UUID, on db: any Database) async throws -> [SourcePart] {
        try await sql(db).raw(
            """
            WITH RECURSIVE layers AS (
                SELECT id, project_id, attempt_id, base_export_id, 0 AS depth
                FROM volume_snapshot_exports WHERE id = \(bind: exportID)
                UNION ALL
                SELECT base.id, base.project_id, base.attempt_id, base.base_export_id, layers.depth + 1
                FROM volume_snapshot_exports AS base JOIN layers ON base.id = layers.base_export_id
            )
            SELECT part.export_id, layers.project_id, part.object_id, part.size_bytes, part.sha256
            FROM layers
            JOIN volume_snapshot_export_parts AS part
                ON part.export_id = layers.id AND part.attempt_id = layers.attempt_id
            ORDER BY layers.depth DESC, part.number
            """
        ).all(decoding: SourcePart.self)
    }

    static func volumeSize(of exportID: UUID, on db: any Database) async throws -> Int64? {
        struct Row: Decodable { let volume_size: Int64 }
        return try await sql(db).raw(
            "SELECT volume_size FROM volume_snapshot_exports WHERE id = \(bind: exportID)"
        ).first(decoding: Row.self)?.volume_size
    }

    /// The complete export of a snapshot that is not being deleted.
    static func completedExport(ofSnapshot snapshotID: UUID, on db: any Database) async throws -> UUID? {
        struct Row: Decodable { let id: UUID }
        return try await sql(db).raw(
            """
            SELECT export.id FROM volume_snapshot_exports AS export
            JOIN volume_snapshots AS snapshot ON snapshot.id = export.snapshot_id
            WHERE snapshot.id = \(bind: snapshotID) AND snapshot.desired_status = 'Present'
              AND export.completed_at IS NOT NULL
            """
        ).first(decoding: Row.self)?.id
    }

    /// A volume that is still fetching files is not late.
    static func sourceWasRead(byVolume volumeID: UUID, on db: any Database) async throws {
        try await extendDeadline(in: "volumes", id: volumeID, on: db)
    }

    // MARK: - Cleaning up

    /// Deletes the exports whose snapshot is gone and that nothing needs any
    /// more, newest layer first, together with their files.
    @discardableResult
    static func sweep(app: Application) async -> Int {
        guard let db = app.liveDB else { return 0 }
        struct Removed: Decodable {
            let id: UUID
            let project_id: UUID
            let environment: String
        }
        do {
            var total = 0
            while !Task.isCancelled {
                let (removed, intents) = try await db.transaction { db in
                    let removed = try await sql(db).raw(
                        """
                        DELETE FROM volume_snapshot_exports AS export
                        WHERE export.snapshot_id IS NULL
                          AND NOT EXISTS (
                              SELECT 1 FROM volume_snapshot_exports AS later
                              WHERE later.base_export_id = export.id)
                          AND NOT EXISTS (
                              SELECT 1 FROM volumes WHERE volumes.source_export_id = export.id)
                        RETURNING export.id, export.project_id, export.environment
                        """
                    ).all(decoding: Removed.self)
                    var intents: [ImageObjectCleanup.Intent] = []
                    for export in removed {
                        intents.append(
                            try await ImageObjectCleanup.recordKeyDeletion(
                                key: objectPrefix(projectID: export.project_id, exportID: export.id),
                                isPrefix: true, delaySeconds: 0, on: db))
                    }
                    return (removed, intents)
                }
                guard !removed.isEmpty else { break }
                total += removed.count
                await ImageObjectCleanup.attempt(intents, app: app)
                for scope in Set(removed.map { [$0.project_id.uuidString, $0.environment] }) {
                    guard let projectID = UUID(uuidString: scope[0]) else { continue }
                    try await QuotaEnforcementService.releaseWorkload(
                        projectID: projectID, environment: scope[1], on: db)
                }
            }
            return total
        } catch {
            app.logger.error("Volume snapshot export sweep failed: \(error)")
            return 0
        }
    }

    // MARK: - Helpers

    private static func extendDeadline(
        in table: String, id: UUID, on db: any Database
    ) async throws {
        let budget = Int(
            OperationResourceKind.volumeSnapshot.completionBudgetSeconds(for: .snapshotExport))
        try await sql(db).raw(
            """
            UPDATE \(ident: table)
            SET convergence_deadline = now() + \(bind: budget) * interval '1 second'
            WHERE id = \(bind: id) AND convergence_deadline IS NOT NULL
            """
        ).run()
    }

    private static func sql(_ db: any Database) throws -> any SQLDatabase {
        guard let sql = db as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "Snapshot exports require a SQL database")
        }
        return sql
    }
}

/// The snapshots whose files this replica is receiving. An agent sends them one
/// after another, so more at a time are refused: their bytes count only once
/// they are recorded.
final class VolumeSnapshotUploads: Sendable {
    private let snapshotIDs = NIOLockedValueBox<Set<UUID>>([])

    func begin(_ snapshotID: UUID) -> Bool {
        snapshotIDs.withLockedValue { $0.insert(snapshotID).inserted }
    }

    func end(_ snapshotID: UUID) {
        snapshotIDs.withLockedValue { _ = $0.remove(snapshotID) }
    }
}

extension Application {
    private struct VolumeSnapshotUploadsKey: StorageKey, LockKey {
        typealias Value = VolumeSnapshotUploads
    }

    var volumeSnapshotUploads: VolumeSnapshotUploads {
        lazyService(VolumeSnapshotUploadsKey.self) { VolumeSnapshotUploads() }
    }
}
