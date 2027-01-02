import Fluent
import Foundation
import StratoShared
import Vapor

/// Changes to buckets.
///
/// Making one takes the account's row, which giving up the account takes too, so
/// no bucket is left without one. Everything else takes the bucket's row.
enum ObjectStorageBuckets {
    static func locked(_ id: UUID, in db: any Database) async throws -> ObjectStorageBucket {
        guard try await ObjectStorageBucket.lockRow(id, on: db),
            let bucket = try await ObjectStorageBucket.find(id, on: db)
        else { throw Abort(.notFound, reason: "Bucket not found") }
        return bucket
    }

    /// The account of a project on a site's gateway, held until the transaction
    /// ends.
    static func account(
        of projectID: UUID, on gatewayID: UUID, in db: any Database
    ) async throws -> ObjectStorageAccount {
        guard let id = try await ObjectStorageAccounts.account(of: projectID, on: gatewayID, in: db)?.requireID(),
            try await ObjectStorageAccount.lockRow(id, on: db),
            let account = try await ObjectStorageAccount.find(id, on: db)
        else {
            throw Abort(
                .conflict, reason: "The project has no object storage on this site yet. Reserve space for it first")
        }
        guard account.deletionRequestedAt == nil else {
            throw Abort(.conflict, reason: "The project's object storage on this site is being deleted")
        }
        return account
    }

    /// Fails if `account` has as many buckets as it can have.
    static func requireRoom(in account: ObjectStorageAccount, _ db: any Database) async throws {
        let id = try account.requireID()
        guard
            try await ObjectStorageBucket.query(on: db).filter(\.$account.$id == id).count()
                < ObjectStorageBucket.maxPerAccount
        else {
            throw Abort(
                .conflict,
                reason: "A project can have \(ObjectStorageBucket.maxPerAccount) buckets on a site, and this one has")
        }
    }

    /// Fails if the bucket is on its way out.
    static func requireStaying(_ bucket: ObjectStorageBucket) throws {
        guard bucket.deletionRequestedAt == nil else {
            throw Abort(.conflict, reason: "The bucket is being deleted")
        }
    }

    static func requestDeletion(of id: UUID, in db: any Database) async throws -> ObjectStorageBucket {
        let bucket = try await locked(id, in: db)
        guard bucket.deletionRequestedAt == nil else { return bucket }
        guard !bucket.isEmptying else {
            throw Abort(.conflict, reason: "The bucket is being emptied. Delete it once that is done")
        }
        try await ServiceBucketRoles.requireReleased(bucket, on: db)
        bucket.deletionRequestedAt = Date()
        bucket.deletionError = nil
        bucket.lastError = nil
        bucket.generation += 1
        try await bucket.save(on: db)
        return bucket
    }

    static func requestEmptying(of id: UUID, in db: any Database) async throws -> ObjectStorageBucket {
        let bucket = try await locked(id, in: db)
        try requireStaying(bucket)
        // One that isn't over yet takes the newer objects along.
        guard !bucket.isEmptying else { return bucket }
        bucket.emptying += 1
        bucket.emptyingError = nil
        bucket.deletionError = nil
        try await bucket.save(on: db)
        return bucket
    }

    /// Takes in what an agent says about an account's buckets.
    static func record(
        _ reports: [ObservedObjectBucket], of accountID: UUID, in db: any Database
    ) async throws {
        for report in reports.sorted(by: { $0.bucketID < $1.bucketID }) {
            guard let id = UUID(uuidString: report.bucketID), try await ObjectStorageBucket.lockRow(id, on: db),
                let bucket = try await ObjectStorageBucket.find(id, on: db), bucket.$account.id == accountID
            else { continue }
            if let emptied = report.optionalEmptied, emptied == bucket.emptying, bucket.isEmptying {
                bucket.change(\.emptied, to: emptied)
                bucket.change(\.emptyingError, to: report.optionalEmptyingError)
            }
            // One about an earlier wish says nothing about this one.
            if report.generation == bucket.generation {
                bucket.change(\.lastError, to: report.optionalLastError)
                if !report.hasLastError {
                    if bucket.deletionRequestedAt == nil {
                        bucket.change(\.observedGeneration, to: report.generation)
                    } else if report.optionalHoldsObjects == true {
                        // Nobody waits for a bucket to become empty by itself, and
                        // it must not vanish the day it does.
                        bucket.deletionRequestedAt = nil
                        bucket.deletionError = "The bucket still holds objects. Empty it first"
                        bucket.generation += 1
                    } else {
                        try await forget([id], in: db)
                        continue
                    }
                }
            }
            if bucket.hasChanges { try await bucket.save(on: db) }
        }
    }

    static func forget(_ ids: [UUID], in db: any Database) async throws {
        try await ObjectStorageKeys.close(ids, in: db)
        try await ObjectStorageRoles.close(ids, in: db)
        try await ServiceBucketRoles.close(ids, on: db)
        try await ObjectStorageBucket.query(on: db).filter(\.$id ~~ ids).delete()
        try await RoleBindingService.revokeAll(nodeType: .bucket, nodeIDs: ids, on: db)
    }

    static let lockNeedsVersions = Abort(.badRequest, reason: "Object lock needs versioning")
}
