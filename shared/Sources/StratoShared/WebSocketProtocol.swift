import Foundation
import SwiftProtobuf

// MARK: - WebSocket Message Types

public enum MessageType: String, Codable, Sendable {
    case agentRegister = "agent_register"
    case agentRegisterResponse = "agent_register_response"
    case agentHeartbeat = "agent_heartbeat"
    case agentUnregister = "agent_unregister"

    case consoleConnect = "console_connect"
    case consoleDisconnect = "console_disconnect"
    case consoleData = "console_data"
    case consoleConnected = "console_connected"
    case consoleDisconnected = "console_disconnected"

    case desiredState = "desired_state"
    case observedState = "observed_state"

    // Unsolicited acknowledgements and registration failures.
    case success = "success"
    case error = "error"
    case vmLog = "vm_log"

    // Live streams and recorded replay are keyed by sessionId.
    case guestExecStart = "guest_exec_start"
    case guestExecStarted = "guest_exec_started"
    case guestExecInput = "guest_exec_input"
    case guestExecOutput = "guest_exec_output"
    case guestExecResize = "guest_exec_resize"
    case guestExecExit = "guest_exec_exit"
    case guestExecClose = "guest_exec_close"
    case guestExecClosed = "guest_exec_closed"
    case guestExecRecordedState = "guest_exec_recorded_state"
    case guestExecRecordedAck = "guest_exec_recorded_ack"

    case sandboxLog = "sandbox_log"

    // Byte streams into a sandbox, keyed by sessionId.
    case sandboxStreamOpen = "sandbox_stream_open"
    case sandboxStreamOpened = "sandbox_stream_opened"
    case sandboxStreamData = "sandbox_stream_data"
    case sandboxStreamWindow = "sandbox_stream_window"
    case sandboxStreamClose = "sandbox_stream_close"
}

// MARK: - Base Message Protocol

public protocol WebSocketMessage: SwiftProtobuf.Message {
    var type: MessageType { get }
    var requestID: String { get }
    var timestamp: Google_Protobuf_Timestamp { get }
}

// MARK: - Agent Messages

public typealias AgentRegisterMessage = Strato_Agent_V1_AgentRegisterMessage
extension Strato_Agent_V1_AgentRegisterMessage: WebSocketMessage {
    public var type: MessageType { .agentRegister }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        agentId: String,
        hostname: String,
        version: String,
        resources: AgentResources,
        architecture: CPUArchitecture = .x86_64,
        hypervisors: [HypervisorSupport] = [],
        networkCapability: NetworkCapability? = nil,
        protocolOffer: Strato_Agent_V1_ProtocolOffer = AgentProtocolCompatibility.localOffer,
        sandboxCapable: Bool = false,
        sandboxNetworkingCapable: Bool = false,
        tpmCapable: Bool = false,
        operatingSystem: OperatingSystem = .current,
        hostInfo: HostInfo? = nil,
        resolverCapable: Bool = false,
        metadataServiceCapable: Bool = false,
        resourceClassEnforcement: [WorkloadResourceClassEnforcement]? = nil,
        dependencyObservations: [NodeDependencyObservation] = []
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonAgentId = agentId
        self._jsonHostname = hostname
        self._jsonVersion = version
        self._jsonResources = resources
        self._jsonArchitecture = architecture
        self._jsonHypervisors = hypervisors
        self._jsonNetworkCapability = networkCapability
        self._jsonProtocolOffer = protocolOffer
        self._jsonSandboxCapable = sandboxCapable
        self._jsonSandboxNetworkingCapable = sandboxNetworkingCapable
        self._jsonTpmCapable = tpmCapable
        self._jsonOperatingSystem = operatingSystem
        self._jsonHostInfo = hostInfo
        self._jsonResolverCapable = resolverCapable
        self._jsonMetadataServiceCapable = metadataServiceCapable
        self._jsonResourceClassEnforcement = resourceClassEnforcement
        self._jsonDependencyObservations = dependencyObservations
    }

}

public typealias AgentHeartbeatMessage = Strato_Agent_V1_AgentHeartbeatMessage
extension Strato_Agent_V1_AgentHeartbeatMessage: WebSocketMessage {
    public var type: MessageType { .agentHeartbeat }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        agentId: String,
        resources: AgentResources,
        dependencyObservations: [NodeDependencyObservation] = [],
        hostResourceTelemetry: HostResourceTelemetry? = nil,
        chassisName: String? = nil,
        uplinkReady: Bool? = nil,
        hostAddresses: [String]? = nil,
        guestIdentityHealth: GuestIdentityHealth? = nil,
        networkPorts: [HostNetworkPort]? = nil
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonAgentId = agentId
        self._jsonResources = resources
        self._jsonDependencyObservations = dependencyObservations
        self._jsonHostResourceTelemetry = hostResourceTelemetry
        self.optionalChassisName = chassisName
        self.optionalUplinkReady = uplinkReady
        if let hostAddresses { self.hostAddresses.values = hostAddresses }
        if let guestIdentityHealth { self.guestIdentityHealth = guestIdentityHealth }
        if let networkPorts { self.networkPorts.values = networkPorts }
    }

}

public typealias AgentUnregisterMessage = Strato_Agent_V1_AgentUnregisterMessage
extension Strato_Agent_V1_AgentUnregisterMessage: WebSocketMessage {
    public var type: MessageType { .agentUnregister }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        agentId: String
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonAgentId = agentId
    }

}

/// Shape of the artifact a `DesiredAgentUpdate` points at.
public typealias AgentUpdateArtifactKind = Strato_Agent_V1_AgentUpdateArtifactKind
extension Strato_Agent_V1_AgentUpdateArtifactKind: Codable {

    public var protocolValue: String {
        switch self {
        case .tarball: return "tarball"
        case .binary: return "binary"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "tarball": self = .tarball
        case "binary": self = .binary
        default: return nil
        }
    }

    public init(from decoder: any Swift.Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let value = Self(rawValue: try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown enum value")
        }
        self = value
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        guard !protocolValue.isEmpty else {
            throw EncodingError.invalidValue(
                self, .init(codingPath: encoder.codingPath, debugDescription: "Unknown enum value"))
        }
        var container = encoder.singleValueContainer()
        try container.encode(protocolValue)
    }
}

public typealias AgentRegisterResponseMessage = Strato_Agent_V1_AgentRegisterResponseMessage
extension Strato_Agent_V1_AgentRegisterResponseMessage: WebSocketMessage {
    public var type: MessageType { .agentRegisterResponse }

    public init(
        requestId: String,
        timestamp: Date = Date(),
        agentId: String,
        name: String,
        agreement: Strato_Agent_V1_ProtocolAgreement
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonAgentId = agentId
        self._jsonName = name
        self._jsonAgreement = agreement
    }

}

public typealias AgentResources = Strato_Agent_V1_AgentResources
extension Strato_Agent_V1_AgentResources: Codable {
    private enum CodingKeys: String, CodingKey {
        case totalCPU
        case availableCPU
        case totalMemory
        case availableMemory
        case totalDisk
        case availableDisk
        case physicalFreeDisk
        case memoryAccounting, availableCPUMicroUnits
    }

    public init(
        totalCPU: Int,
        availableCPU: Int,
        totalMemory: Int64,
        availableMemory: Int64,
        totalDisk: Int64,
        availableDisk: Int64,
        physicalFreeDisk: Int64? = nil,
        memoryAccounting: HostMemoryAccounting? = nil,
        availableCPUMicroUnits: Int64? = nil
    ) {
        self.init()
        self._jsonAvailableCPUMicroUnits = availableCPUMicroUnits
        self._jsonMemoryAccounting = memoryAccounting
        self._jsonTotalCPU = totalCPU
        self._jsonAvailableCPU = availableCPU
        self._jsonTotalMemory = totalMemory
        self._jsonAvailableMemory = availableMemory
        self._jsonTotalDisk = totalDisk
        self._jsonAvailableDisk = availableDisk
        self._jsonPhysicalFreeDisk = physicalFreeDisk ?? availableDisk
    }

    public init(from decoder: Swift.Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self._jsonAvailableCPUMicroUnits = try container.decodeIfPresent(Int64.self, forKey: .availableCPUMicroUnits)
        self._jsonMemoryAccounting = try container.decodeIfPresent(HostMemoryAccounting.self, forKey: .memoryAccounting)
        self._jsonTotalCPU = try container.decode(Int.self, forKey: .totalCPU)
        self._jsonAvailableCPU = try container.decode(Int.self, forKey: .availableCPU)
        self._jsonTotalMemory = try container.decode(Int64.self, forKey: .totalMemory)
        self._jsonAvailableMemory = try container.decode(Int64.self, forKey: .availableMemory)
        self._jsonTotalDisk = try container.decode(Int64.self, forKey: .totalDisk)
        self._jsonAvailableDisk = try container.decode(Int64.self, forKey: .availableDisk)
        self._jsonPhysicalFreeDisk =
            try container.decodeIfPresent(Int64.self, forKey: .physicalFreeDisk)
            ?? self._jsonAvailableDisk
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try validateProtocol()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(_jsonAvailableCPUMicroUnits, forKey: .availableCPUMicroUnits)
        try container.encodeIfPresent(_jsonMemoryAccounting, forKey: .memoryAccounting)
        try container.encode(_jsonTotalCPU, forKey: .totalCPU)
        try container.encode(_jsonAvailableCPU, forKey: .availableCPU)
        try container.encode(_jsonTotalMemory, forKey: .totalMemory)
        try container.encode(_jsonAvailableMemory, forKey: .availableMemory)
        try container.encode(_jsonTotalDisk, forKey: .totalDisk)
        try container.encode(_jsonAvailableDisk, forKey: .availableDisk)
        try container.encode(_jsonPhysicalFreeDisk, forKey: .physicalFreeDisk)
    }

}

// MARK: - Image Information

/// Download information for a single typed artifact within an image's set.
///
/// The `downloadURL` is a control-plane-relative path
/// (`/api/projects/{p}/images/{i}/download?artifact={kind}`). The agent
/// resolves it against the control-plane base URL it already dials and
/// authenticates the fetch with its SPIFFE SVID over mTLS — there is no
/// credential in the URL itself (issue #493).
public typealias ArtifactInfo = Strato_Agent_V1_ArtifactInfo
extension Strato_Agent_V1_ArtifactInfo {

    public init(
        kind: ArtifactKind,
        filename: String,
        checksum: String,
        size: Int64,
        downloadURL: String
    ) {
        self.init()
        self._jsonKind = kind
        self._jsonFilename = filename
        self._jsonChecksum = checksum
        self._jsonSize = size
        self._jsonDownloadURL = downloadURL
    }

}

/// Contains information for the agent to download and cache an image.
///
/// Every stored file is represented exactly once in `artifacts`. Hypervisor
/// drivers select the kind they require and fail explicitly when it is absent.
public typealias ImageInfo = Strato_Agent_V1_ImageInfo
extension Strato_Agent_V1_ImageInfo {

    public init(
        imageId: UUID,
        projectId: UUID,
        architecture: CPUArchitecture,
        artifacts: [ArtifactInfo]
    ) {
        self.init()
        self._jsonImageId = imageId
        self._jsonProjectId = projectId
        self._jsonArchitecture = architecture
        self._jsonArtifacts = artifacts
    }

    /// The artifact of a given kind, if present in the set.
    public func artifact(ofKind kind: ArtifactKind) -> ArtifactInfo? {
        _jsonArtifacts.first { $0._jsonKind == kind }
    }

}

// MARK: - Response Messages

/// An unsolicited registration, heartbeat, or unregister acknowledgement.
/// `requestId` is retained for log correlation; no sender awaits it.
public typealias SuccessMessage = Strato_Agent_V1_SuccessMessage
extension Strato_Agent_V1_SuccessMessage: WebSocketMessage {
    public var type: MessageType { .success }

    public init(
        requestId: String,
        timestamp: Date = Date(),
        message: String? = nil
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonMessage = message
    }

}

public typealias ErrorMessage = Strato_Agent_V1_ErrorMessage
extension Strato_Agent_V1_ErrorMessage: WebSocketMessage {
    public var type: MessageType { .error }

    /// Well-known values for `code`.
    public enum ErrorCode {
        /// The agent's credential/enrollment was rejected permanently (today:
        /// an enrollment with no organization scope). Named for the bearer
        /// tokens that predated SVID-only auth (wire v11) — the string
        /// survives because deployed agents key their "stop reconnecting and
        /// exit" behavior on it. Retrying can never succeed without operator
        /// action.
        public static let invalidToken = "invalid_token"

        /// The agent's wire protocol version predates desired-state sync,
        /// which the control plane requires (issue #261). Retrying without
        /// upgrading the agent can never succeed.
        public static let unsupportedProtocolVersion = "unsupported_protocol_version"
    }

    public init(
        requestId: String,
        timestamp: Date = Date(),
        error: String,
        details: String? = nil,
        code: String? = nil
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonError = error
        self._jsonDetails = details
        self._jsonCode = code
    }

}

/// A version-tolerant JSON tree for data whose complete schema is not owned by
/// Strato. Unknown object fields and array elements remain available without
/// falling back to unchecked `Any` values.
public enum JSONValue: Codable, Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public init(from decoder: Swift.Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let arrayValue = try? container.decode([JSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: JSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.typeMismatch(
                JSONValue.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unsupported type"))
        }
    }

    public func encode(to encoder: Swift.Encoder) throws {
        var container = encoder.singleValueContainer()

        switch self {
        case .string(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    public var objectValue: [String: JSONValue]? {
        guard case .object(let value) = self else { return nil }
        return value
    }

    public var arrayValue: [JSONValue]? {
        guard case .array(let value) = self else { return nil }
        return value
    }

    public var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    public subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }

    public func decode<T: Decodable>(as type: T.Type) throws -> T {
        let data = try WireProtocol.makeEncoder().encode(self)
        return try WireProtocol.makeDecoder().decode(type, from: data)
    }
}

// MARK: - Console Operation Messages

/// Which of a VM's consoles a session attaches to (issue #566).
///
/// Only `console_connect` carries this — once a session exists both sides key
/// it by `sessionId`, and the bytes in either direction are opaque, so
/// `console_data` and `console_disconnect` stay stream-agnostic.
public typealias ConsoleStream = Strato_Agent_V1_ConsoleStream
extension Strato_Agent_V1_ConsoleStream {

    public var protocolValue: String {
        switch self {
        case .serial: return "Serial"
        case .vnc: return "Vnc"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "Serial": self = .serial
        case "Vnc": self = .vnc
        default: return nil
        }
    }

}

public typealias ConsoleConnectMessage = Strato_Agent_V1_ConsoleConnectMessage
extension Strato_Agent_V1_ConsoleConnectMessage: WebSocketMessage {
    public var type: MessageType { .consoleConnect }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        vmId: String,
        sessionId: String,
        stream: ConsoleStream = .serial
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonVmId = vmId
        self._jsonSessionId = sessionId
        self._jsonStream = stream
    }

}

public typealias ConsoleDisconnectMessage = Strato_Agent_V1_ConsoleDisconnectMessage
extension Strato_Agent_V1_ConsoleDisconnectMessage: WebSocketMessage {
    public var type: MessageType { .consoleDisconnect }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        vmId: String,
        sessionId: String
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonVmId = vmId
        self._jsonSessionId = sessionId
    }

}

public typealias ConsoleDataMessage = Strato_Agent_V1_ConsoleDataMessage
extension Strato_Agent_V1_ConsoleDataMessage: WebSocketMessage {
    public var type: MessageType { .consoleData }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        vmId: String,
        sessionId: String,
        data: String
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonVmId = vmId
        self._jsonSessionId = sessionId
        self._jsonData = data
    }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        vmId: String,
        sessionId: String,
        rawData: Data
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonVmId = vmId
        self._jsonSessionId = sessionId
        self.data = rawData
    }

    public var rawData: Data? {
        hasData ? data : nil
    }

}

public typealias ConsoleConnectedMessage = Strato_Agent_V1_ConsoleConnectedMessage
extension Strato_Agent_V1_ConsoleConnectedMessage: WebSocketMessage {
    public var type: MessageType { .consoleConnected }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        vmId: String,
        sessionId: String
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonVmId = vmId
        self._jsonSessionId = sessionId
    }

}

public typealias ConsoleDisconnectedMessage = Strato_Agent_V1_ConsoleDisconnectedMessage
extension Strato_Agent_V1_ConsoleDisconnectedMessage: WebSocketMessage {
    public var type: MessageType { .consoleDisconnected }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        vmId: String,
        sessionId: String,
        reason: String? = nil
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonVmId = vmId
        self._jsonSessionId = sessionId
        self._jsonReason = reason
    }

}

// MARK: - Message Envelope

// MARK: - VM Log Messages

/// Log level for VM log messages
public typealias VMLogLevel = Strato_Agent_V1_VMLogLevel
extension Strato_Agent_V1_VMLogLevel {

    public var protocolValue: String {
        switch self {
        case .debug: return "debug"
        case .info: return "info"
        case .warning: return "warning"
        case .error: return "error"
        case .unknown: return "unknown"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "debug": self = .debug
        case "info": self = .info
        case "warning": self = .warning
        case "error": self = .error
        case "unknown": self = .unknown
        default: return nil
        }
    }

    public static var knownCases: [Self] { [.debug, .info, .warning, .error, .unknown] }

}

/// Source of the log message
public typealias VMLogSource = Strato_Agent_V1_VMLogSource
extension Strato_Agent_V1_VMLogSource {

    public var protocolValue: String {
        switch self {
        case .agent: return "agent"
        case .unknown: return "unknown"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "agent": self = .agent
        case "unknown": self = .unknown
        default: return nil
        }
    }

    public static var knownCases: [Self] { [.agent, .unknown] }

}

/// Type of VM event
public typealias VMEventType = Strato_Agent_V1_VMEventType
extension Strato_Agent_V1_VMEventType {

    public var protocolValue: String {
        switch self {
        case .statusChange: return "status_change"
        case .operation: return "operation"
        case .error: return "error"
        case .info: return "info"
        case .unknown: return "unknown"
        case .unspecified, .UNRECOGNIZED: return ""
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "status_change": self = .statusChange
        case "operation": self = .operation
        case "error": self = .error
        case "info": self = .info
        case "unknown": self = .unknown
        default: return nil
        }
    }

    public static var knownCases: [Self] { [.statusChange, .operation, .error, .info, .unknown] }

}

/// VM log message sent from agent to control plane
public typealias VMLogMessage = Strato_Agent_V1_VMLogMessage
extension Strato_Agent_V1_VMLogMessage: WebSocketMessage {
    public var type: MessageType { .vmLog }

    public init(
        requestId: String = UUID().uuidString,
        timestamp: Date = Date(),
        vmId: String,
        level: VMLogLevel,
        source: VMLogSource,
        eventType: VMEventType,
        message: String,
        operation: String? = nil
    ) {
        self.init()
        self._jsonRequestId = requestId
        self._jsonTimestamp = timestamp
        self._jsonVmId = vmId
        self._jsonLevel = level
        self._jsonSource = source
        self._jsonEventType = eventType
        self._jsonMessage = message
        self._jsonOperation = operation
    }

}
