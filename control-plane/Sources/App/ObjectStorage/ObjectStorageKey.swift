import Fluent
import Foundation
import StratoShared
import Vapor

/// An S3 access key of a project, for clients outside Strato (#1680). It opens
/// the buckets that it was made for, and no others.
final class ObjectStorageKey: Model, @unchecked Sendable {
    static let schema = "object_storage_keys"

    /// Each key is a user on the gateway, which allows an account a thousand.
    static let maxPerAccount = 500
    /// The gateway limits how long a policy may be.
    static let maxBuckets = 50

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "account_id")
    var account: ObjectStorageAccount

    /// Unique in the account, among the keys that weren't rotated or revoked.
    @Field(key: "name")
    var name: String

    @Field(key: "access")
    var access: ObjectStorageKeyAccess

    @Field(key: "access_key")
    var accessKey: String

    /// The encrypted secret. Nil once the gateway has the key.
    @OptionalParent(key: "secret_ref")
    var secret: StoredSecret?

    @Siblings(through: ObjectStorageKeyBucket.self, from: \.$key, to: \.$bucket)
    var buckets: [ObjectStorageBucket]

    /// The gateway itself refuses the key from then on. Strato revokes it soon
    /// after.
    @OptionalField(key: "expires_at")
    var expiresAt: Date?

    /// The key that took the place of this one.
    @OptionalField(key: "replaced_by_id")
    var replacedByID: UUID?

    @Field(key: "generation")
    var generation: Int64

    @Field(key: "observed_generation")
    var observedGeneration: Int64

    /// Why the agent couldn't do what was wanted.
    @OptionalField(key: "last_error")
    var lastError: String?

    /// The row stays until the gateway no longer knows the key.
    @OptionalField(key: "deletion_requested_at")
    var deletionRequestedAt: Date?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(
        accountID: UUID, name: String, access: ObjectStorageKeyAccess, accessKey: String, secretID: UUID,
        expiresAt: Date?
    ) {
        self.$account.id = accountID
        self.name = name
        self.access = access
        self.accessKey = accessKey
        self.$secret.id = secretID
        self.expiresAt = expiresAt
        self.generation = 1
        self.observedGeneration = 0
    }

    var status: ObjectStorageAccountStatus {
        if deletionRequestedAt != nil { return .deleting }
        if lastError != nil { return .error }
        return observedGeneration == generation ? .ready : .pending
    }

    /// Needs `buckets` and `secret`.
    func desired(_ secrets: SecretsEncryptionService) throws -> DesiredObjectKey {
        let isDeleted = deletionRequestedAt != nil
        return DesiredObjectKey(
            keyId: try requireID(), generation: generation, isDeleted: isDeleted, accessKey: accessKey,
            secretKey: isDeleted ? nil : try secret.map { try secrets.decrypt($0.encryptedValue) },
            writes: access == .readWrite, buckets: buckets.map(\.name).sorted(), expiresAt: expiresAt)
    }

    /// Twenty characters, of which none is easily taken for another.
    static func newAccessKey() -> String { "ST" + random(18, of: "ABCDEFGHJKLMNPQRSTUVWXYZ23456789") }

    /// 238 random bits, without characters that need escaping anywhere.
    static func newSecretKey() -> String {
        random(40, of: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
    }

    private static func random(_ count: Int, of alphabet: String) -> String {
        var generator = SystemRandomNumberGenerator()
        let alphabet = Array(alphabet)
        return String((0..<count).map { _ in alphabet.randomElement(using: &generator)! })
    }
}

final class ObjectStorageKeyBucket: Model, @unchecked Sendable {
    static let schema = "object_storage_key_buckets"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "key_id")
    var key: ObjectStorageKey

    @Parent(key: "bucket_id")
    var bucket: ObjectStorageBucket

    init() {}

    init(keyID: UUID, bucketID: UUID) {
        self.$key.id = keyID
        self.$bucket.id = bucketID
    }
}

enum ObjectStorageKeyAccess: String, Codable, Sendable {
    case read
    case readWrite

    /// What somebody must be allowed to do on a bucket to hand it out.
    var actions: [String] {
        switch self {
        case .read: ["bucket:readObjects"]
        case .readWrite: ["bucket:readObjects", "bucket:writeObjects"]
        }
    }
}

struct CreateObjectStorageKeyRequest: Content, ValidatedRequestBody {
    var name: String
    let access: ObjectStorageKeyAccess
    var bucketIds: [UUID]
    let expiresAt: Date?

    mutating func validate() throws {
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...100).contains(name.count) else {
            throw Abort(.badRequest, reason: "'name' must have 1 to 100 characters")
        }
        bucketIds = Set(bucketIds).sorted { $0.uuidString < $1.uuidString }
        guard (1...ObjectStorageKey.maxBuckets).contains(bucketIds.count) else {
            throw Abort(
                .badRequest, reason: "'bucketIds' must name 1 to \(ObjectStorageKey.maxBuckets) buckets")
        }
    }
}

struct RotateObjectStorageKeyRequest: Content, ValidatedRequestBody {
    static let maxOverlapHours = 24 * 30

    /// How long the old key keeps working. A day if this is absent.
    let overlapHours: Int?
    /// When the new key ends. Like the old one if this is absent.
    let expiresAt: Date?

    mutating func validate() throws {
        guard (0...Self.maxOverlapHours).contains(overlapHours ?? 0) else {
            throw Abort(.badRequest, reason: "'overlapHours' must be between 0 and \(Self.maxOverlapHours)")
        }
    }

    var overlap: TimeInterval { TimeInterval((overlapHours ?? 24) * 3600) }
}

struct ObjectStorageKeyResponse: Content {
    struct Bucket: Content {
        let id: UUID
        let name: String
    }

    let id: UUID
    let name: String
    let projectId: UUID
    let siteId: UUID
    /// The URL that S3 clients use.
    let endpoint: String
    let access: ObjectStorageKeyAccess
    let buckets: [Bucket]
    let accessKeyId: String
    /// Only in the answer to the request that made the key.
    let secretAccessKey: String?
    let expiresAt: Date?
    let replacedById: UUID?
    let status: ObjectStorageAccountStatus
    let lastError: String?
    let createdAt: Date?
    let updatedAt: Date?

    /// Needs the key's `buckets`.
    init(
        from key: ObjectStorageKey, in projectID: UUID, on gateway: ObjectStorageGateway, secret: String? = nil
    ) throws {
        id = try key.requireID()
        name = key.name
        projectId = projectID
        siteId = gateway.$site.id
        endpoint = gateway.endpoint
        access = key.access
        buckets = try key.buckets.map { Bucket(id: try $0.requireID(), name: $0.name) }.sorted { $0.name < $1.name }
        accessKeyId = key.accessKey
        secretAccessKey = secret
        expiresAt = key.expiresAt
        replacedById = key.replacedByID
        status = key.status
        lastError = key.lastError
        createdAt = key.createdAt
        updatedAt = key.updatedAt
    }
}
