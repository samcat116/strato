import Foundation
import SwiftProtobuf

/// A site's S3 gateway, for the one agent that manages it (ADR 0014).
public typealias DesiredObjectStorage = Strato_Agent_V1_DesiredObjectStorage
extension Strato_Agent_V1_DesiredObjectStorage {

    public init(
        gatewayId: UUID, generation: Int64, endpoint: String, adminEndpoint: String, caCertificates: String? = nil,
        accessKey: String,
        secretKey: String, clusterId: String? = nil, accounts: [DesiredObjectAccount] = [],
        identityIssuer: String? = nil
    ) {
        self.init()
        self.gatewayID = gatewayId.uuidString
        self.generation = generation
        self.endpoint = endpoint
        self.adminEndpoint = adminEndpoint
        self.optionalCaCertificates = caCertificates
        self.accessKey = accessKey
        self.secretKey = secretKey
        self.optionalClusterID = clusterId
        self.accounts.values = accounts
        self.optionalIdentityIssuer = identityIssuer
    }

}

/// A private way to a site's S3 gateway for guests on some networks (ADR 0024).
public typealias DesiredPrivateObjectStorage = Strato_Agent_V1_DesiredPrivateObjectStorage
extension Strato_Agent_V1_DesiredPrivateObjectStorage {

    public init(endpoint: String, networkIds: [UUID]) {
        self.init()
        self.endpoint = endpoint
        self.networkIds.values = networkIds.map(\.uuidString)
    }

}

/// What that agent last saw there.
public typealias ObservedObjectStorage = Strato_Agent_V1_ObservedObjectStorage
extension Strato_Agent_V1_ObservedObjectStorage {

    public init(
        gatewayId: String, generation: Int64, release: String? = nil, lastError: String? = nil,
        clusterId: String? = nil,
        accounts: [ObservedObjectAccount] = []
    ) {
        self.init()
        self.gatewayID = gatewayId
        self.generation = generation
        self.optionalRelease = release
        self.optionalLastError = lastError
        self.optionalClusterID = clusterId
        self.accounts.values = accounts
    }

}

/// The space of one project on a gateway.
public typealias DesiredObjectAccount = Strato_Agent_V1_DesiredObjectAccount
extension Strato_Agent_V1_DesiredObjectAccount {

    public init(
        accountId: String, tenant: String, name: String, generation: Int64, maxBytes: Int64, isDeleted: Bool,
        buckets: [DesiredObjectBucket] = [], keys: [DesiredObjectKey] = [], roles: [DesiredObjectRole] = []
    ) {
        self.init()
        self.accountID = accountId
        self.tenant = tenant
        self.name = name
        self.generation = generation
        self.maxBytes = maxBytes
        self.isDeleted = isDeleted
        self.buckets.values = buckets
        self.keys.values = keys
        self.roles.values = roles
    }

}

/// How the gateway has it.
public typealias ObservedObjectAccount = Strato_Agent_V1_ObservedObjectAccount
extension Strato_Agent_V1_ObservedObjectAccount {

    public init(
        accountId: String, generation: Int64, lastError: String? = nil, buckets: [ObservedObjectBucket] = [],
        keys: [ObservedObjectKey] = [], roles: [ObservedObjectRole] = [], usage: ObservedObjectAccountUsage? = nil
    ) {
        self.init()
        self.accountID = accountId
        self.generation = generation
        self.optionalLastError = lastError
        self.buckets.values = buckets
        self.keys.values = keys
        self.roles.values = roles
        if let usage { self.usage = usage }
    }

}

/// What is in an account.
public typealias ObservedObjectAccountUsage = Strato_Agent_V1_ObservedObjectAccountUsage
extension Strato_Agent_V1_ObservedObjectAccountUsage {

    public init(measuredAt: Date, bytes: Int64, objects: Int64, traffic: ObservedObjectAccountTraffic? = nil) {
        self.init()
        self.measuredAt = Google_Protobuf_Timestamp(date: measuredAt)
        self.bytes = bytes
        self.objects = objects
        if let traffic { self.traffic = traffic }
    }

}

/// What clients did with an account's objects in the last 24 hours.
public typealias ObservedObjectAccountTraffic = Strato_Agent_V1_ObservedObjectAccountTraffic
extension Strato_Agent_V1_ObservedObjectAccountTraffic {

    public init(requests: Int64, receivedBytes: Int64, sentBytes: Int64) {
        self.init()
        self.requests = requests
        self.receivedBytes = receivedBytes
        self.sentBytes = sentBytes
    }

}

/// A bucket of a project.
public typealias DesiredObjectBucket = Strato_Agent_V1_DesiredObjectBucket
extension Strato_Agent_V1_DesiredObjectBucket {

    public init(
        bucketId: UUID, name: String, generation: Int64, isDeleted: Bool = false, objectLock: Bool = false,
        versioning: Bool = false, publicRead: Bool = false, expirationDays: Int32? = nil,
        noncurrentExpirationDays: Int32? = nil, emptying: Int64? = nil
    ) {
        self.init()
        self.bucketID = bucketId.uuidString
        self.name = name
        self.generation = generation
        self.isDeleted = isDeleted
        self.objectLock = objectLock
        self.versioning = versioning
        self.publicRead = publicRead
        self.optionalExpirationDays = expirationDays
        self.optionalNoncurrentExpirationDays = noncurrentExpirationDays
        self.optionalEmptying = emptying
    }

}

/// How the gateway has it.
public typealias ObservedObjectBucket = Strato_Agent_V1_ObservedObjectBucket
extension Strato_Agent_V1_ObservedObjectBucket {

    public init(
        bucketId: String, generation: Int64, lastError: String? = nil, holdsObjects: Bool? = nil, emptied: Int64? = nil,
        emptyingError: String? = nil, usage: ObservedObjectBucketUsage? = nil
    ) {
        self.init()
        self.bucketID = bucketId
        self.generation = generation
        self.optionalLastError = lastError
        self.optionalHoldsObjects = holdsObjects
        self.optionalEmptied = emptied
        self.optionalEmptyingError = emptyingError
        if let usage { self.usage = usage }
    }

}

/// What is in a bucket.
public typealias ObservedObjectBucketUsage = Strato_Agent_V1_ObservedObjectBucketUsage
extension Strato_Agent_V1_ObservedObjectBucketUsage {

    public init(bytes: Int64, objects: Int64) {
        self.init()
        self.bytes = bytes
        self.objects = objects
    }

}

/// An access key of a project, for clients outside Strato.
public typealias DesiredObjectKey = Strato_Agent_V1_DesiredObjectKey
extension Strato_Agent_V1_DesiredObjectKey {

    public init(
        keyId: UUID, generation: Int64, isDeleted: Bool = false, accessKey: String, secretKey: String? = nil,
        writes: Bool, buckets: [String], expiresAt: Date? = nil
    ) {
        self.init()
        self.keyID = keyId.uuidString
        self.generation = generation
        self.isDeleted = isDeleted
        self.accessKey = accessKey
        self.optionalSecretKey = secretKey
        self.writes = writes
        self.buckets.values = buckets
        if let expiresAt { self.expiresAt = Google_Protobuf_Timestamp(date: expiresAt) }
    }

}

/// How the gateway has it.
public typealias ObservedObjectKey = Strato_Agent_V1_ObservedObjectKey
extension Strato_Agent_V1_ObservedObjectKey {

    public init(keyId: String, generation: Int64, lastError: String? = nil) {
        self.init()
        self.keyID = keyId
        self.generation = generation
        self.optionalLastError = lastError
    }

}

/// What one VM may do with a project's buckets, without an access key.
public typealias DesiredObjectRole = Strato_Agent_V1_DesiredObjectRole
extension Strato_Agent_V1_DesiredObjectRole {

    public init(roleId: UUID, generation: Int64, spiffeId: String?, reads: [String], writes: [String]) {
        self.init()
        self.roleID = roleId.uuidString
        self.generation = generation
        self.optionalSpiffeID = spiffeId
        self.reads.values = reads
        self.writes.values = writes
    }

    /// Only the installation's HTTPS discovery endpoint and registered SPIFFE
    /// paths are supported. Never infer an issuer from a subject or API trust.
    public static func supportsIssuer(_ issuer: String) -> Bool {
        guard let url = URLComponents(string: issuer), url.scheme == "https",
            let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
            url.query == nil, url.fragment == nil, url.path.hasSuffix("/api/public/identity")
        else { return false }
        // Allow RFC 3986 unreserved characters in the path. The literal issuer
        // also forms the IAM provider ARN and condition keys, so exclude wildcards.
        return issuer.wholeMatch(of: #/https://[A-Za-z0-9._:-]+/[A-Za-z0-9._~:/-]+/#) != nil
    }

    public static let maxServiceSubjects = 20

    public static func supportsSubject(_ subject: String) -> Bool {
        guard subject.utf8.count <= 512,
            subject.wholeMatch(of: #/spiffe://[a-z0-9._-]+(/[a-zA-Z0-9._-]+)+/#) != nil
        else { return false }
        let parts = subject.dropFirst("spiffe://".count).split(separator: "/")
        return !["vm", "agent", "sandbox"].contains(String(parts[1]))
            && !parts.contains(".") && !parts.contains("..")
    }

    public var gatewayName: String {
        hasServiceAccountSubjects ? Self.serviceName(roleId: roleID) : Self.name(roleId: roleID)
    }

    public static func serviceName(roleId: String) -> String { "strato-sa-\(roleId.lowercased())" }

    public static func serviceARN(roleId: UUID, accountId: String) -> String {
        "arn:aws:iam::\(accountId):role/\(serviceName(roleId: roleId.uuidString))"
    }

    /// The role's name in the account.
    public static func name(roleId: String) -> String { "vm-\(roleId.lowercased())" }

    public static func arn(roleId: UUID, accountId: String) -> String {
        "arn:aws:iam::\(accountId):role/\(name(roleId: roleId.uuidString))"
    }

}

/// How the gateway has it.
public typealias ObservedObjectRole = Strato_Agent_V1_ObservedObjectRole
extension Strato_Agent_V1_ObservedObjectRole {

    public init(roleId: String, generation: Int64, lastError: String? = nil) {
        self.init()
        self.roleID = roleId
        self.generation = generation
        self.optionalLastError = lastError
    }

}
