import Foundation

/// A site's S3 gateway, for the one agent that manages it (ADR 0014).
public typealias DesiredObjectStorage = Strato_Agent_V1_DesiredObjectStorage
extension Strato_Agent_V1_DesiredObjectStorage {

    public init(
        gatewayId: UUID, generation: Int64, endpoint: String, adminEndpoint: String, caCertificates: String? = nil,
        accessKey: String,
        secretKey: String, clusterId: String? = nil, accounts: [DesiredObjectAccount] = []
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

    public init(accountId: String, tenant: String, name: String, generation: Int64, maxBytes: Int64, isDeleted: Bool) {
        self.init()
        self.accountID = accountId
        self.tenant = tenant
        self.name = name
        self.generation = generation
        self.maxBytes = maxBytes
        self.isDeleted = isDeleted
    }

}

/// How the gateway has it.
public typealias ObservedObjectAccount = Strato_Agent_V1_ObservedObjectAccount
extension Strato_Agent_V1_ObservedObjectAccount {

    public init(accountId: String, generation: Int64, lastError: String? = nil) {
        self.init()
        self.accountID = accountId
        self.generation = generation
        self.optionalLastError = lastError
    }

}
