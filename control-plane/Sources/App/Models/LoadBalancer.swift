import Fluent
import Foundation
import Vapor

enum LoadBalancerProtocol: String, Codable, CaseIterable, Sendable {
    case tcp
    case udp
}

enum LoadBalancerDesiredState: String, Codable, Sendable {
    case active
}

enum LoadBalancerObservedState: String, Codable, Sendable {
    case pending
    case active
    case error
}

enum LoadBalancerBackendHealth: String, Codable, Sendable {
    case unknown
    case online
    case offline
    case error
}

/// A project-scoped L4 virtual IP realized by OVN's native Load_Balancer
/// table (STR-28). The VIP is allocated from the logical network's subnet by
/// `IPAMService`, under the same per-network lock as workload NIC addresses.
final class LoadBalancer: Model, @unchecked Sendable {
    static let schema = "load_balancers"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "name")
    var name: String

    @Parent(key: "project_id")
    var project: Project

    @Parent(key: "logical_network_id")
    var logicalNetwork: LogicalNetwork

    @Field(key: "vip")
    var vip: String

    @Field(key: "protocol")
    var protocolName: LoadBalancerProtocol

    @Field(key: "desired_state")
    var desiredState: LoadBalancerDesiredState

    @Field(key: "observed_state")
    var observedState: LoadBalancerObservedState

    @Field(key: "generation")
    var generation: Int64

    @Field(key: "observed_generation")
    var observedGeneration: Int64

    @OptionalField(key: "last_error")
    var lastError: String?

    @Field(key: "health_check_enabled")
    var healthCheckEnabled: Bool

    @Field(key: "health_check_interval_seconds")
    var healthCheckIntervalSeconds: Int

    @Field(key: "health_check_timeout_seconds")
    var healthCheckTimeoutSeconds: Int

    @Field(key: "health_check_success_threshold")
    var healthCheckSuccessThreshold: Int

    @Field(key: "health_check_failure_threshold")
    var healthCheckFailureThreshold: Int

    @Children(for: \.$loadBalancer)
    var listeners: [LoadBalancerListener]

    @Children(for: \.$loadBalancer)
    var backends: [LoadBalancerBackend]

    @OptionalParent(key: "created_by_id")
    var createdBy: User?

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

    init(
        id: UUID? = nil,
        name: String,
        projectID: UUID,
        logicalNetworkID: UUID,
        vip: String,
        protocolName: LoadBalancerProtocol,
        healthCheck: LoadBalancerHealthCheckConfig = .disabled,
        createdByID: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.$project.id = projectID
        self.$logicalNetwork.id = logicalNetworkID
        self.vip = vip
        self.protocolName = protocolName
        self.desiredState = .active
        self.observedState = .pending
        self.generation = 1
        self.observedGeneration = 0
        self.lastError = nil
        self.healthCheckEnabled = healthCheck.enabled
        self.healthCheckIntervalSeconds = healthCheck.intervalSeconds
        self.healthCheckTimeoutSeconds = healthCheck.timeoutSeconds
        self.healthCheckSuccessThreshold = healthCheck.successThreshold
        self.healthCheckFailureThreshold = healthCheck.failureThreshold
        self.$createdBy.id = createdByID
        self.labels = [:]
        self.annotations = [:]
    }

    /// Both API mutations and observations must read after taking the same row
    /// lock. Generation guards must see prior commits so a delayed report
    /// cannot move observedGeneration backwards after waiting for another writer.
    /// The caller must hold a transaction for the entire read/modify/write.
    static func lockAndFetch(_ id: UUID, on db: any Database) async throws -> LoadBalancer? {
        guard
            case .applied = try await DesiredStateGenerationWriter.lockCurrent(
                schema: schema, id: id, on: db)
        else { return nil }
        return try await find(id, on: db)
    }

    var healthCheck: LoadBalancerHealthCheckConfig {
        get {
            LoadBalancerHealthCheckConfig(
                enabled: healthCheckEnabled,
                intervalSeconds: healthCheckIntervalSeconds,
                timeoutSeconds: healthCheckTimeoutSeconds,
                successThreshold: healthCheckSuccessThreshold,
                failureThreshold: healthCheckFailureThreshold)
        }
        set {
            healthCheckEnabled = newValue.enabled
            healthCheckIntervalSeconds = newValue.intervalSeconds
            healthCheckTimeoutSeconds = newValue.timeoutSeconds
            healthCheckSuccessThreshold = newValue.successThreshold
            healthCheckFailureThreshold = newValue.failureThreshold
        }
    }
}

extension LoadBalancer: Content {}

final class LoadBalancerListener: Model, @unchecked Sendable {
    static let schema = "load_balancer_listeners"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "load_balancer_id")
    var loadBalancer: LoadBalancer

    @Field(key: "port")
    var port: Int

    @Field(key: "backend_port")
    var backendPort: Int

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(id: UUID? = nil, loadBalancerID: UUID, port: Int, backendPort: Int) {
        self.id = id
        self.$loadBalancer.id = loadBalancerID
        self.port = port
        self.backendPort = backendPort
    }
}

extension LoadBalancerListener: Content {}

/// One backend address shared by every listener on a load balancer. A backend
/// is either a VM NIC (`interface_id`) or an off-platform address (`address`).
/// The NIC FK cascades: deleting a VM or detaching the NIC removes the backend
/// and leaves the load balancer in place.
final class LoadBalancerBackend: Model, @unchecked Sendable {
    static let schema = "load_balancer_backends"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "load_balancer_id")
    var loadBalancer: LoadBalancer

    @OptionalParent(key: "interface_id")
    var interface: VMNetworkInterface?

    @OptionalField(key: "address")
    var address: String?

    @Field(key: "health_status")
    var healthStatus: LoadBalancerBackendHealth

    @OptionalField(key: "last_health_check_at")
    var lastHealthCheckAt: Date?

    @OptionalField(key: "offline_since")
    var offlineSince: Date?

    @OptionalField(key: "offline_generation")
    var offlineGeneration: Int64?

    @OptionalField(key: "offline_controller_epoch")
    var offlineControllerEpoch: Int64?

    // A rolling upgrade can still have an older replica updating health
    // without maintaining the offline window. Its sample breaks the streak.
    @OptionalField(key: "offline_through")
    var offlineThrough: Date?

    /// Count only the span between actual samples. Waiting on one old offline
    /// result cannot finish a retirement, even after a controller restart.
    func offlineStart(for generation: Int64, epoch: Int64, sample: Date) -> Date {
        guard healthStatus == .offline, offlineGeneration == generation,
            offlineControllerEpoch == epoch, offlineThrough == lastHealthCheckAt,
            let offlineSince, let lastHealthCheckAt, offlineSince <= lastHealthCheckAt,
            (0...Agent.dependencyObservationStaleAfter).contains(sample.timeIntervalSince(lastHealthCheckAt))
        else { return sample }
        return offlineSince
    }

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        loadBalancerID: UUID,
        interfaceID: UUID? = nil,
        address: String? = nil
    ) {
        self.id = id
        self.$loadBalancer.id = loadBalancerID
        self.$interface.id = interfaceID
        self.address = address
        self.healthStatus = .unknown
        self.lastHealthCheckAt = nil
    }
}

extension LoadBalancerBackend: Content {}

// MARK: - DTOs

struct LoadBalancerHealthCheckConfig: Content, Equatable, Sendable {
    let enabled: Bool
    let intervalSeconds: Int
    let timeoutSeconds: Int
    let successThreshold: Int
    let failureThreshold: Int

    static let disabled = LoadBalancerHealthCheckConfig(
        enabled: false, intervalSeconds: 5, timeoutSeconds: 2,
        successThreshold: 1, failureThreshold: 3)

    func validate() throws {
        guard (1...300).contains(intervalSeconds) else {
            throw Abort(.badRequest, reason: "Health-check interval must be 1-300 seconds")
        }
        guard (1...60).contains(timeoutSeconds), timeoutSeconds <= intervalSeconds else {
            throw Abort(
                .badRequest, reason: "Health-check timeout must be 1-60 seconds and no longer than the interval")
        }
        guard (1...10).contains(successThreshold), (1...10).contains(failureThreshold) else {
            throw Abort(.badRequest, reason: "Health-check thresholds must be 1-10")
        }
    }
}

struct CreateLoadBalancerRequest: Content, ValidatedRequestBody {
    var name: String
    let projectId: UUID?
    let logicalNetworkId: UUID
    let `protocol`: LoadBalancerProtocol
    let healthCheck: LoadBalancerHealthCheckConfig?
    var labels: [String: String]? = nil
    var annotations: [String: String]? = nil

    mutating func validate() throws {
        try Validate.labels(labels, annotations: annotations)
        name = try Validate.name(name)
    }
}

struct UpdateLoadBalancerRequest: Content, ValidatedRequestBody {
    var name: String?
    let `protocol`: LoadBalancerProtocol?
    let healthCheck: LoadBalancerHealthCheckConfig?
    var labels: [String: String]? = nil
    var annotations: [String: String]? = nil

    mutating func validate() throws {
        try Validate.labels(labels, annotations: annotations)
        name = try Validate.name(name)
    }
}

struct CreateLoadBalancerListenerRequest: Content {
    let port: Int
    let backendPort: Int
}

typealias UpdateLoadBalancerListenerRequest = CreateLoadBalancerListenerRequest

struct CreateLoadBalancerBackendRequest: Content {
    let vmId: UUID?
    let nicIndex: Int?
    let ipAddress: String?
}

struct LoadBalancerListenerResponse: Content, Sendable {
    let id: UUID
    let port: Int
    let backendPort: Int

    init(from listener: LoadBalancerListener) throws {
        id = try listener.requireID()
        port = listener.port
        backendPort = listener.backendPort
    }
}

struct LoadBalancerBackendResponse: Content, Sendable {
    let id: UUID
    let interfaceId: UUID?
    let vmId: UUID?
    let nicIndex: Int?
    let ipAddress: String?
    let healthStatus: LoadBalancerBackendHealth
    let lastHealthCheckAt: Date?

    init(
        from backend: LoadBalancerBackend, interface: VMNetworkInterface? = nil, currentGeneration: Bool
    ) throws {
        id = try backend.requireID()
        interfaceId = backend.$interface.id
        vmId = interface?.$vm.id
        nicIndex = interface?.orderIndex
        ipAddress = interface?.ipv4Address?.address ?? backend.address
        // A disconnected controller cannot withdraw its last positive result.
        // Keep the timestamp for diagnostics, but expire the verdict just as
        // we do other agent dependency observations.
        lastHealthCheckAt = backend.lastHealthCheckAt
        let age = lastHealthCheckAt.map { Date().timeIntervalSince($0) } ?? .infinity
        if !currentGeneration {
            // A recent probe can still refer to a superseded listener or backend mapping.
            healthStatus = .unknown
        } else if backend.lastHealthCheckAt == nil && backend.healthStatus == .error {
            // A placement failure is not a timed Service_Monitor sample.
            healthStatus = .error
        } else {
            healthStatus = abs(age) <= Agent.dependencyObservationStaleAfter ? backend.healthStatus : .unknown
        }
    }
}

struct LoadBalancerResponse: Content, Sendable {
    let id: UUID
    let name: String
    let projectId: UUID
    let logicalNetworkId: UUID
    let logicalNetworkName: String?
    let vip: String
    let `protocol`: LoadBalancerProtocol
    let desiredState: LoadBalancerDesiredState
    let observedState: LoadBalancerObservedState
    let generation: Int64
    let observedGeneration: Int64
    let lastError: String?
    let healthCheck: LoadBalancerHealthCheckConfig
    let listeners: [LoadBalancerListenerResponse]
    let backends: [LoadBalancerBackendResponse]
    let labels: [String: String]
    let annotations: [String: String]
    let createdAt: Date?
    let updatedAt: Date?

    init(
        from loadBalancer: LoadBalancer,
        listeners: [LoadBalancerListener] = [],
        backends: [(LoadBalancerBackend, VMNetworkInterface?)] = []
    ) throws {
        id = try loadBalancer.requireID()
        name = loadBalancer.name
        projectId = loadBalancer.$project.id
        logicalNetworkId = loadBalancer.$logicalNetwork.id
        logicalNetworkName = loadBalancer.$logicalNetwork.value?.name
        vip = loadBalancer.vip
        `protocol` = loadBalancer.protocolName
        desiredState = loadBalancer.desiredState
        observedState = loadBalancer.observedState
        generation = loadBalancer.generation
        observedGeneration = loadBalancer.observedGeneration
        lastError = loadBalancer.lastError
        healthCheck = loadBalancer.healthCheck
        self.listeners = try listeners.map(LoadBalancerListenerResponse.init(from:))
        let current = loadBalancer.observedGeneration == loadBalancer.generation
        self.backends = try backends.map {
            try LoadBalancerBackendResponse(from: $0.0, interface: $0.1, currentGeneration: current)
        }
        labels = loadBalancer.labels
        annotations = loadBalancer.annotations
        createdAt = loadBalancer.createdAt
        updatedAt = loadBalancer.updatedAt
    }
}
