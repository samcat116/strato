import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Changes to access keys.
///
/// Making one takes the account's row and then those of its buckets, so that
/// neither can go away meanwhile. Everything else takes the key's row.
enum ObjectStorageKeys {
    struct Made {
        let key: ObjectStorageKey
        let secret: String
    }

    static func create(
        _ input: CreateObjectStorageKeyRequest, for projectID: UUID, on gatewayID: UUID,
        secrets: SecretsEncryptionService, in db: any Database
    ) async throws -> Made {
        let account = try await ObjectStorageBuckets.account(of: projectID, on: gatewayID, in: db)
        let now = try await ClusterClock.read(on: db).date
        try requireFuture(input.expiresAt, at: now)
        return try await make(
            name: input.name, access: input.access, bucketIDs: input.bucketIds, expiresAt: input.expiresAt,
            in: account, secrets: secrets, db)
    }

    /// Makes a key like `id`, which ends after the overlap.
    static func rotate(
        _ id: UUID, _ input: RotateObjectStorageKeyRequest, for projectID: UUID, on gatewayID: UUID,
        secrets: SecretsEncryptionService, in db: any Database
    ) async throws -> Made {
        let account = try await ObjectStorageBuckets.account(of: projectID, on: gatewayID, in: db)
        let old = try await locked(id, in: db)
        let now = try await ClusterClock.read(on: db).date
        guard old.deletionRequestedAt == nil, old.expiresAt.map({ $0 > now }) ?? true else {
            throw Abort(.conflict, reason: "The key was revoked or has expired. Create a new one")
        }
        guard old.replacedByID == nil else {
            throw Abort(.conflict, reason: "The key was already rotated. Rotate the one that replaced it")
        }
        try requireFuture(input.expiresAt, at: now)
        let bucketIDs = try await old.$buckets.query(on: db).all(\.$id).sorted { $0.uuidString < $1.uuidString }
        guard !bucketIDs.isEmpty else {
            throw Abort(.conflict, reason: "All buckets of the key were deleted. Revoke it and create a new one")
        }
        // Its name is free only from here on.
        let newID = UUID()
        old.replacedByID = newID
        let end = now.addingTimeInterval(input.overlap)
        let expiresAt = input.expiresAt ?? old.expiresAt
        old.expiresAt = min(old.expiresAt ?? end, end)
        old.generation += 1
        old.lastError = nil
        if input.overlap == 0 { old.deletionRequestedAt = now }
        try await old.save(on: db)
        return try await make(
            id: newID, name: old.name, access: old.access, bucketIDs: bucketIDs, expiresAt: expiresAt, in: account,
            secrets: secrets, db)
    }

    private static func make(
        id: UUID? = nil, name: String, access: ObjectStorageKeyAccess, bucketIDs: [UUID], expiresAt: Date?,
        in account: ObjectStorageAccount, secrets: SecretsEncryptionService, _ db: any Database
    ) async throws -> Made {
        let accountID = try account.requireID()
        guard
            try await ObjectStorageKey.query(on: db).filter(\.$account.$id == accountID).count()
                < ObjectStorageKey.maxPerAccount
        else {
            throw Abort(
                .conflict,
                reason: "A project can have \(ObjectStorageKey.maxPerAccount) access keys on a site, and this one has")
        }
        for id in bucketIDs {
            let bucket = try await ObjectStorageBuckets.locked(id, in: db)
            // Another project's looks like one that doesn't exist.
            guard bucket.$account.id == accountID else { throw Abort(.notFound, reason: "Bucket not found") }
            guard bucket.deletionRequestedAt == nil else {
                throw Abort(.conflict, reason: "The bucket '\(bucket.name)' is being deleted")
            }
        }
        let secret = ObjectStorageKey.newSecretKey()
        let stored = StoredSecret(purpose: .objectStorageAccessKey, encryptedValue: try secrets.encrypt(secret))
        try await stored.save(on: db)
        let key = ObjectStorageKey(
            accountID: accountID, name: name, access: access, accessKey: ObjectStorageKey.newAccessKey(),
            secretID: try stored.requireID(), expiresAt: expiresAt)
        key.id = id ?? UUID()
        try await key.create(on: db)
        let keyID = try key.requireID()
        try await bucketIDs.map { ObjectStorageKeyBucket(keyID: keyID, bucketID: $0) }.create(on: db)
        try await key.$buckets.load(on: db)
        return Made(key: key, secret: secret)
    }

    private static func requireFuture(_ expiry: Date?, at now: Date) throws {
        guard let expiry, expiry <= now else { return }
        throw Abort(.badRequest, reason: "'expiresAt' must be in the future")
    }

    static func locked(_ id: UUID, in db: any Database) async throws -> ObjectStorageKey {
        guard try await ObjectStorageKey.lockRow(id, on: db), let key = try await ObjectStorageKey.find(id, on: db)
        else { throw missing }
        return key
    }

    /// Returns whether this is news.
    static func revoke(_ id: UUID, in db: any Database) async throws -> Bool {
        let key = try await locked(id, in: db)
        guard key.deletionRequestedAt == nil else { return false }
        key.deletionRequestedAt = Date()
        key.generation += 1
        key.lastError = nil
        try await key.save(on: db)
        return true
    }

    /// Takes in what an agent says about an account's keys.
    static func record(_ reports: [ObservedObjectKey], of accountID: UUID, in db: any Database) async throws {
        for report in reports.sorted(by: { $0.keyID < $1.keyID }) {
            guard let id = UUID(uuidString: report.keyID), try await ObjectStorageKey.lockRow(id, on: db),
                let key = try await ObjectStorageKey.find(id, on: db), key.$account.id == accountID,
                // One about an earlier wish says nothing about this one.
                report.generation == key.generation
            else { continue }
            key.change(\.lastError, to: report.optionalLastError)
            if !report.hasLastError {
                if key.deletionRequestedAt != nil {
                    try await forget([key], in: db)
                    continue
                }
                key.change(\.observedGeneration, to: report.generation)
                if let secretID = key.$secret.id {
                    key.$secret.id = nil
                    try await key.save(on: db)
                    try await StoredSecret.query(on: db).filter(\.$id == secretID).delete()
                    continue
                }
            }
            if key.hasChanges { try await key.save(on: db) }
        }
    }

    /// Before `bucketIDs` are forgotten: their names may be taken again, and
    /// no key must open the next bucket.
    static func close(_ bucketIDs: [UUID], in db: any Database) async throws {
        guard let sql = db as? any SQLDatabase else { throw ConvergenceWriteError.unsupportedDatabase }
        let links = ObjectStorageKeyBucket.query(on: db).filter(\.$bucket.$id ~~ bucketIDs)
        let keyIDs = Set(try await links.copy().all(\.$key.$id)).sorted { $0.uuidString < $1.uuidString }
        try await links.delete()
        for id in keyIDs {
            try await sql.raw(
                """
                UPDATE object_storage_keys SET generation = generation + 1, last_error = NULL, updated_at = now()
                WHERE id = \(bind: id)
                """
            ).run()
        }
    }

    /// Asks for all keys of an account that is being given up to go.
    static func revokeAll(of accountID: UUID, in db: any Database) async throws {
        for id in try await ObjectStorageKey.query(on: db).filter(\.$account.$id == accountID).sort(\.$id).all(\.$id) {
            _ = try await revoke(id, in: db)
        }
    }

    static func forgetAll(of accountID: UUID, in db: any Database) async throws {
        try await forget(
            try await ObjectStorageKey.query(on: db).filter(\.$account.$id == accountID).all(), in: db)
    }

    private static func forget(_ keys: [ObjectStorageKey], in db: any Database) async throws {
        try await ObjectStorageKey.query(on: db).filter(\.$id ~~ keys.compactMap(\.id)).delete()
        try await StoredSecret.query(on: db).filter(\.$id ~~ keys.compactMap(\.$secret.id)).delete()
    }

    /// Revokes the keys that have expired. The gateway refuses them by itself, so
    /// this only cleans up. Returns the gateways that have to know.
    static func sweep(app: Application, at instant: ClusterInstant) async throws -> Set<UUID> {
        var gateways: Set<UUID> = []
        let expired = try await ObjectStorageKey.query(on: app.db).filter(\.$expiresAt <= instant.date)
            .filter(\.$deletionRequestedAt == nil).with(\.$account).all()
        for key in expired {
            let id = try key.requireID()
            guard try await app.db.transaction({ db in try await revoke(id, in: db) }) else { continue }
            gateways.insert(key.account.$gateway.id)
            await app.audit.record(
                AuditRecord(
                    eventType: AuditEventType.objectStorageKeyExpired.rawValue, resourceType: "object-storage-keys",
                    resourceID: id.uuidString,
                    metadata: [
                        "name": key.name, "accessKeyId": key.accessKey,
                        "projectId": key.account.$project.id.uuidString,
                    ]))
        }
        return gateways
    }

    static let missing = Abort(.notFound, reason: "Access key not found")
}
