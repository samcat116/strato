import Fluent
import Foundation
import StratoShared
import Vapor

/// What a VM may do in buckets of its project without an access key (#1682). The
/// gateway has a role for it, which only the VM's own identity can take.
final class ObjectStorageRole: Model, @unchecked Sendable {
    static let schema = "object_storage_roles"

    /// What the gateway allows an account.
    static let maxPerAccount = 1000

    /// A part of the role's name on the gateway.
    @ID(key: .id)
    var id: UUID?

    @Parent(key: "vm_id")
    var vm: VM

    /// A VM has one S3 endpoint, so all its buckets are in one account.
    @Parent(key: "account_id")
    var account: ObjectStorageAccount

    /// None while the gateway hasn't taken the last one away yet.
    @Children(for: \.$role)
    var grants: [ObjectStorageRoleBucket]

    @Field(key: "generation")
    var generation: Int64

    @Field(key: "observed_generation")
    var observedGeneration: Int64

    /// Why the agent couldn't do what was wanted.
    @OptionalField(key: "last_error")
    var lastError: String?

    /// Why the VM's host can't get credentials for the role, as of its last report.
    @OptionalField(key: "credentials_problem")
    var credentialsProblem: String?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(vmID: UUID, accountID: UUID) {
        self.id = UUID()
        self.$vm.id = vmID
        self.$account.id = accountID
        self.generation = 0
        self.observedGeneration = 0
    }

    /// Needs `grants`.
    var status: ObjectStorageAccountStatus {
        if lastError != nil { return .error }
        if grants.isEmpty { return .deleting }
        return observedGeneration == generation ? .ready : .pending
    }

    /// Needs `grants` and their buckets.
    func desired(spiffeID: String?) throws -> DesiredObjectRole {
        let names = Dictionary(grouping: grants, by: \.access).mapValues { $0.map(\.bucket.name).sorted() }
        return DesiredObjectRole(
            roleId: try requireID(), generation: generation, spiffeId: spiffeID, reads: names[.read] ?? [],
            writes: names[.readWrite] ?? [])
    }
}

final class ObjectStorageRoleBucket: Model, @unchecked Sendable {
    static let schema = "object_storage_role_buckets"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "role_id")
    var role: ObjectStorageRole

    @Parent(key: "bucket_id")
    var bucket: ObjectStorageBucket

    @Field(key: "access")
    var access: ObjectStorageKeyAccess

    init() {}

    init(roleID: UUID, bucketID: UUID, access: ObjectStorageKeyAccess) {
        self.$role.id = roleID
        self.$bucket.id = bucketID
        self.access = access
    }
}

struct SetVMBucketAccessRequest: Content {
    let access: ObjectStorageKeyAccess
}

struct VMBucketAccessResponse: Content {
    struct Bucket: Content {
        let id: UUID
        /// Absent if the caller may not see the bucket.
        let name: String?
        let access: ObjectStorageKeyAccess
    }

    let vmId: UUID
    let buckets: [Bucket]
    /// Absent if the VM has no access to any bucket.
    let status: ObjectStorageAccountStatus?
    let lastError: String?
    /// Why the VM can't get credentials, although the gateway may be ready.
    let issue: String?
    let siteId: UUID?
    /// The URL that S3 clients in the VM use.
    let endpoint: String?
    let roleArn: String?
}
