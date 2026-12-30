import Fluent
import Foundation
import StratoShared
import Vapor

/// An S3 bucket of a project, in its account on a site's gateway (ADR 0014,
/// #1678). Strato is the only one to make and delete buckets.
final class ObjectStorageBucket: Model, @unchecked Sendable {
    static let schema = "object_storage_buckets"

    /// What the gateway allows an account by default.
    static let maxPerAccount = 1000

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "account_id")
    var account: ObjectStorageAccount

    @Parent(key: "project_id")
    var project: Project

    /// The account's gateway and tenant, which names are unique in.
    @Parent(key: "gateway_id")
    var gateway: ObjectStorageGateway

    @Field(key: "tenant")
    var tenant: String

    @Field(key: "name")
    var name: String

    /// Whether objects can be protected from deletion. Never changes.
    @Field(key: "object_lock")
    var objectLock: Bool

    @Field(key: "versioning")
    var versioning: Bool

    /// Whether anyone may read an object whose name they know.
    @Field(key: "public_read")
    var publicRead: Bool

    /// Days after which objects are deleted.
    @OptionalField(key: "expiration_days")
    var expirationDays: Int?

    /// Days after which replaced and deleted versions are gone for good.
    @OptionalField(key: "noncurrent_expiration_days")
    var noncurrentExpirationDays: Int?

    @Field(key: "generation")
    var generation: Int64

    @Field(key: "observed_generation")
    var observedGeneration: Int64

    /// Why the agent couldn't do what was wanted.
    @OptionalField(key: "last_error")
    var lastError: String?

    /// The row stays until the gateway no longer has the bucket.
    @OptionalField(key: "deletion_requested_at")
    var deletionRequestedAt: Date?

    /// Why the last deletion was called off.
    @OptionalField(key: "deletion_error")
    var deletionError: String?

    /// Goes up with each request to delete everything in the bucket.
    @Field(key: "emptying")
    var emptying: Int64

    /// The last of those requests that is over.
    @Field(key: "emptied")
    var emptied: Int64

    /// Why there were still objects after it.
    @OptionalField(key: "emptying_error")
    var emptyingError: String?

    /// When the agent asked for what follows. See `ObjectStorageUsage`.
    @OptionalField(key: "measured_at")
    var measuredAt: Date?

    @OptionalField(key: "used_bytes")
    var usedBytes: Int64?

    @OptionalField(key: "object_count")
    var objectCount: Int64?

    /// See `LabeledResource`.
    @Field(key: "labels")
    var labels: [String: String]

    /// See `LabeledResource`.
    @Field(key: "annotations")
    var annotations: [String: String]

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(_ request: CreateObjectStorageBucketRequest, in account: ObjectStorageAccount) throws {
        self.$account.id = try account.requireID()
        self.$project.id = account.$project.id
        self.$gateway.id = account.$gateway.id
        self.tenant = account.tenant
        self.name = request.name
        self.objectLock = request.objectLock ?? false
        self.versioning = request.versioning ?? objectLock
        self.publicRead = request.publicRead ?? false
        self.expirationDays = request.expirationDays
        self.noncurrentExpirationDays = request.noncurrentExpirationDays
        self.generation = 1
        self.observedGeneration = 0
        self.emptying = 0
        self.emptied = 0
        self.labels = [:]
        self.annotations = request.annotations ?? [:]
    }

    var status: ObjectStorageAccountStatus {
        if deletionRequestedAt != nil { return .deleting }
        if lastError != nil { return .error }
        return observedGeneration == generation ? .ready : .pending
    }

    var isEmptying: Bool { emptying > emptied }

    var desired: DesiredObjectBucket {
        get throws {
            DesiredObjectBucket(
                bucketId: try requireID(), name: name, generation: generation, isDeleted: deletionRequestedAt != nil,
                objectLock: objectLock, versioning: versioning, publicRead: publicRead,
                expirationDays: expirationDays.map(Int32.init),
                noncurrentExpirationDays: noncurrentExpirationDays.map(Int32.init),
                // An agent carries out what it is told of, so what is over must
                // not be told again.
                emptying: isEmptying ? emptying : nil)
        }
    }
}

enum ObjectStorageBucketRules {
    static let maxDays = 36_500

    /// S3's rules, without dots: those don't work with a wildcard certificate.
    static func validate(name: String) throws {
        guard name.wholeMatch(of: /[a-z0-9][a-z0-9-]{1,61}[a-z0-9]/) != nil, !name.hasPrefix("xn--") else {
            throw Abort(
                .badRequest,
                reason: "A bucket's name has 3 to 63 lowercase letters, digits and hyphens, and starts and ends "
                    + "with a letter or a digit")
        }
    }

    static func validate(days: Int?, _ field: String, orZero: Bool = false) throws {
        guard let days else { return }
        let least = orZero ? 0 : 1
        guard (least...maxDays).contains(days) else {
            throw Abort(.badRequest, reason: "'\(field)' must be between \(least) and \(maxDays)")
        }
    }
}

struct CreateObjectStorageBucketRequest: Content, ValidatedRequestBody {
    var name: String
    let projectId: UUID?
    let siteId: UUID
    let objectLock: Bool?
    let versioning: Bool?
    let publicRead: Bool?
    let expirationDays: Int?
    let noncurrentExpirationDays: Int?
    var labels: [String: String]? = nil
    var annotations: [String: String]? = nil

    mutating func validate() throws {
        try Validate.labels(labels, annotations: annotations)
        try ObjectStorageBucketRules.validate(name: name)
        try ObjectStorageBucketRules.validate(days: expirationDays, "expirationDays")
        try ObjectStorageBucketRules.validate(days: noncurrentExpirationDays, "noncurrentExpirationDays")
        if objectLock == true, versioning == false { throw ObjectStorageBuckets.lockNeedsVersions }
    }
}

/// What isn't there stays as it is.
struct UpdateObjectStorageBucketRequest: Content, ValidatedRequestBody {
    let versioning: Bool?
    let publicRead: Bool?
    /// 0 keeps objects forever.
    let expirationDays: Int?
    /// 0 keeps old versions forever.
    let noncurrentExpirationDays: Int?
    var labels: [String: String]? = nil
    var annotations: [String: String]? = nil

    mutating func validate() throws {
        try Validate.labels(labels, annotations: annotations)
        try ObjectStorageBucketRules.validate(days: expirationDays, "expirationDays", orZero: true)
        try ObjectStorageBucketRules.validate(
            days: noncurrentExpirationDays, "noncurrentExpirationDays", orZero: true)
    }

    /// Changes `bucket`, and returns whether the gateway has to know.
    func apply(to bucket: ObjectStorageBucket) throws -> Bool {
        if bucket.objectLock, versioning == false { throw ObjectStorageBuckets.lockNeedsVersions }
        let before = (
            bucket.versioning, bucket.publicRead, bucket.expirationDays, bucket.noncurrentExpirationDays
        )
        if let versioning { bucket.versioning = versioning }
        if let publicRead { bucket.publicRead = publicRead }
        if let expirationDays { bucket.expirationDays = expirationDays == 0 ? nil : expirationDays }
        if let noncurrentExpirationDays {
            bucket.noncurrentExpirationDays = noncurrentExpirationDays == 0 ? nil : noncurrentExpirationDays
        }
        return before
            != (bucket.versioning, bucket.publicRead, bucket.expirationDays, bucket.noncurrentExpirationDays)
    }
}

struct ObjectStorageBucketResponse: Content {
    let id: UUID
    let name: String
    let projectId: UUID
    let siteId: UUID
    /// The URL that S3 clients use, with the bucket's name.
    let endpoint: String
    let objectLock: Bool
    let versioning: Bool
    let publicRead: Bool
    /// Where anyone finds the objects. A request without a signature has no
    /// organization, so it has to name the tenant.
    let publicUrl: String?
    let expirationDays: Int?
    let noncurrentExpirationDays: Int?
    let status: ObjectStorageAccountStatus
    let lastError: String?
    let deletionError: String?
    let isEmptying: Bool
    let emptyingError: String?
    /// Nil until it was measured.
    let usage: ObjectStorageBucketUsage?
    let labels: [String: String]?
    let annotations: [String: String]?
    let createdAt: Date?
    let updatedAt: Date?

    init(from bucket: ObjectStorageBucket, on gateway: ObjectStorageGateway) throws {
        id = try bucket.requireID()
        name = bucket.name
        projectId = bucket.$project.id
        siteId = gateway.$site.id
        endpoint = gateway.endpoint
        objectLock = bucket.objectLock
        versioning = bucket.versioning
        publicRead = bucket.publicRead
        publicUrl = bucket.publicRead ? "\(gateway.endpoint)/\(bucket.tenant):\(bucket.name)/" : nil
        expirationDays = bucket.expirationDays
        noncurrentExpirationDays = bucket.noncurrentExpirationDays
        status = bucket.status
        lastError = bucket.lastError
        deletionError = bucket.deletionError
        isEmptying = bucket.isEmptying
        emptyingError = bucket.emptyingError
        usage = ObjectStorageBucketUsage(of: bucket)
        labels = bucket.labels
        annotations = bucket.annotations
        createdAt = bucket.createdAt
        updatedAt = bucket.updatedAt
    }
}
