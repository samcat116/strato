import Foundation

/// A site's S3 gateway, for the one agent that manages it (ADR 0014).
public typealias DesiredObjectStorage = Strato_Agent_V1_DesiredObjectStorage
extension Strato_Agent_V1_DesiredObjectStorage {

    public init(
        gatewayId: UUID, endpoint: String, adminEndpoint: String, caCertificates: String? = nil, accessKey: String,
        secretKey: String
    ) {
        self.init()
        self.gatewayID = gatewayId.uuidString
        self.endpoint = endpoint
        self.adminEndpoint = adminEndpoint
        self.optionalCaCertificates = caCertificates
        self.accessKey = accessKey
        self.secretKey = secretKey
    }

}

/// What that agent last saw there.
public typealias ObservedObjectStorage = Strato_Agent_V1_ObservedObjectStorage
extension Strato_Agent_V1_ObservedObjectStorage {

    public init(gatewayId: String, release: String? = nil, lastError: String? = nil) {
        self.init()
        self.gatewayID = gatewayId
        self.optionalRelease = release
        self.optionalLastError = lastError
    }

}
