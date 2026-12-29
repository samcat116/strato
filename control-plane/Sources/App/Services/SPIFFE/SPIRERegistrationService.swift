import Foundation
import SPIREServerAPI
import Vapor

// MARK: - SPIRE Registration Service

/// Provisions hypervisor nodes in SPIRE as part of the agent enrollment flow.
/// Through the SPIRE Server registration API it owns:
///
/// - a one-time **join token** the node's spire-agent uses for node
///   attestation, bound to the stable node ID `spiffe://<td>/node/<name>`
///   (so re-provisioning the same node keeps the same identity), and
/// - a **workload registration entry** entitling the node's strato-agent to
///   `spiffe://<td>/agent/<name>` — the identity `SPIREService` expects on
///   the mTLS WebSocket path.
///
/// Deleting an unused enrollment or deregistering an agent removes the entry
/// again, which stops SVID issuance for that node.
public struct SPIRERegistrationService: Sendable {
    private let api: any SPIREServerAPI
    private let config: SPIRERegistrationConfig
    private let logger: Logger

    public init(api: any SPIREServerAPI, config: SPIRERegistrationConfig, logger: Logger) {
        self.api = api
        self.config = config
        self.logger = logger
    }

    /// The workload SVID identity for an agent, matching what
    /// `SPIREService.validateAgentIdentity` accepts.
    public func agentSPIFFEID(agentName: String) -> String {
        "spiffe://\(config.trustDomain)/agent/\(agentName)"
    }

    /// The stable node identity assigned at join-token attestation.
    public func nodeSPIFFEID(agentName: String) -> String {
        "spiffe://\(config.trustDomain)/node/\(agentName)"
    }

    /// The trust domain SPIFFE IDs are issued under.
    public var trustDomain: String { config.trustDomain }

    /// The address (host:port) nodes dial for attestation, carried by the
    /// bootstrap bundle.
    public var serverPublicAddress: String { config.serverPublicAddress }

    /// The control plane's own identity, which agents pin.
    public var controlPlaneSPIFFEID: String { "spiffe://\(config.trustDomain)/control-plane" }

    /// List every workload registration entry known to the SPIRE server.
    /// Read-only; backs the Workload Identity view.
    public func listRegistrationEntries() async throws -> [SPIREEntry] {
        try await api.listEntries()
    }

    /// List every agent node that has attested to the SPIRE server. Read-only.
    public func listAttestedNodes() async throws -> [SPIREAgent] {
        try await api.listAgents()
    }

    /// List the trust domain's configured federation relationships and the peer
    /// bundles SPIRE currently holds for them. Read-only; backs the Workload
    /// Identity view's Federation panel.
    public func listFederationRelationships() async throws -> [SPIREFederationRelationship] {
        try await api.listFederationRelationships()
    }

    /// The trust domain's own bundle, including the JWT authorities that verify
    /// JWT-SVIDs issued in it (issue #495). Read-only.
    public func getBundle() async throws -> SPIREBundle {
        try await api.getBundle()
    }

    /// Mint a one-shot bearer credential for an already-registered identity.
    ///
    /// Unlike every provisioning operation below, this creates no registration
    /// object that can later be deleted to revoke the result. Its expiry is the
    /// revocation window, so callers must apply their issuance policy before
    /// reaching this passthrough.
    public func mintJWTSVID(
        spiffeID: String,
        audience: [String],
        ttlSeconds: Int32
    ) async throws -> SPIREJWTSVID {
        try await api.mintJWTSVID(
            spiffeID: spiffeID, audience: audience, ttlSeconds: ttlSeconds)
    }

    /// Create or reconcile the durable workload grant without minting a node
    /// attestation token. Enrollment creation uses this so the SPIRE bearer
    /// secret does not exist until a host presents its bootstrap token.
    public func prepareAgent(
        named agentName: String
    ) async throws -> SPIREAgentConfiguration {
        guard Self.isValidAgentName(agentName) else {
            throw SPIRERegistrationError.invalidAgentName(agentName)
        }

        let nodeID = nodeSPIFFEID(agentName: agentName)
        let spiffeID = agentSPIFFEID(agentName: agentName)

        let entryResult: SPIREEntryCreationResult
        do {
            entryResult = try await api.createEntry(
                spiffeID: spiffeID,
                parentID: nodeID,
                selectors: config.agentSelectors,
                x509SVIDTTLSeconds: Int32(config.svidTTLSeconds)
            )
        } catch {
            logger.error(
                "SPIRE workload entry creation failed",
                metadata: [
                    "strato.agent.name": .string(agentName),
                    "error": .string("\(error)"),
                ])
            throw error
        }

        let entryReused: Bool
        if case .alreadyExists = entryResult { entryReused = true } else { entryReused = false }

        logger.info(
            "Provisioned agent in SPIRE",
            metadata: [
                "strato.agent.name": .string(agentName),
                "strato.agent.identity": .string(spiffeID),
                "entryID": .string(entryResult.entryID),
                "entryReused": .string(entryReused ? "yes" : "no"),
            ])

        return SPIREAgentConfiguration(
            spiffeID: spiffeID,
            nodeID: nodeID,
            trustDomain: config.trustDomain,
            serverAddress: config.serverPublicAddress
        )
    }

    /// Mint a one-time SPIRE node-attestation token for the stable identity
    /// prepared at enrollment creation. The caller owns the issuance window;
    /// this method only validates the name and binds the token to the node ID.
    public func mintAgentJoinToken(named agentName: String, ttlSeconds: Int32) async throws
        -> SPIREAgentJoinToken
    {
        guard Self.isValidAgentName(agentName) else {
            throw SPIRERegistrationError.invalidAgentName(agentName)
        }
        let token = try await api.createJoinToken(
            ttlSeconds: ttlSeconds, agentID: nodeSPIFFEID(agentName: agentName))
        return SPIREAgentJoinToken(value: token.value, expiresAt: token.expiresAt)
    }

    /// Withdraw the node identity earlier join tokens attested to, leaving the
    /// workload entry in place. Every join token gets its own alias to the
    /// stable node ID, so without this a renewed node's previous SPIRE identity
    /// would keep working beside the new one. Call before minting the
    /// replacement: deletion is by node ID and would remove the new alias too.
    ///
    /// This cuts off a previous agent that is still running. SPIRE attests it
    /// as `spire/agent/join_token/<token>`, and only the alias connects that to
    /// the node ID the workload entry is under, so at its next sync it is no
    /// longer issued the workload identity. The replacement's alias names
    /// another token. Evicting the node ID would not add to that: it is not an
    /// attested agent's ID, and SPIRE rejects the call.
    public func withdrawNodeIdentity(named agentName: String) async throws {
        let nodeID = nodeSPIFFEID(agentName: agentName)
        _ = try await tolerateNothingToRemove(0) {
            try await self.api.deleteEntries(spiffeID: nodeID)
        }
    }

    /// Best-effort rollback of a prepared grant when its enrollment could not
    /// be persisted. Failures are logged, not thrown — the caller is already
    /// propagating the original error, and an orphaned entry is recreated or
    /// reused on retry.
    public func rollbackProvisioning(agentName: String) async {
        do {
            _ = try await api.deleteEntries(spiffeID: agentSPIFFEID(agentName: agentName))
            _ = try await api.deleteEntries(spiffeID: nodeSPIFFEID(agentName: agentName))
        } catch {
            logger.warning(
                "Failed to roll back SPIRE provisioning; the entry will be reused on retry",
                metadata: [
                    "strato.agent.name": .string(agentName),
                    "error": .string("\(error)"),
                ])
        }
    }

    /// Remove the agent's workload entry *and* its join-token node alias,
    /// stopping further SVID issuance for the node. Deleting the alias is what
    /// actually kills an outstanding join token: SPIRE join tokens cannot be
    /// revoked, so without this a reissued grant for the same name would let
    /// the previously revoked bootstrap command attest as the same stable node
    /// ID and reach the recreated workload entry. Throws when SPIRE cannot be
    /// reached — callers must fail closed rather than report a revocation that
    /// did not happen.
    public func deprovisionAgent(named agentName: String) async throws {
        let spiffeID = agentSPIFFEID(agentName: agentName)
        let nodeID = nodeSPIFFEID(agentName: agentName)
        let workloadDeleted = try await tolerateNothingToRemove(0) {
            try await self.api.deleteEntries(spiffeID: spiffeID)
        }
        let aliasesDeleted = try await tolerateNothingToRemove(0) {
            try await self.api.deleteEntries(spiffeID: nodeID)
        }

        // Entry deletion stops issuance, and without its alias a node that
        // attested with a join token doesn't regain it when a replacement
        // grant recreates the workload entry. This also evicts an agent that
        // attested as the node ID itself; for join tokens there is none, and
        // SPIRE's refusal counts as nothing to remove.
        let evicted = try await tolerateNothingToRemove(false) {
            try await self.api.evictAgent(spiffeID: nodeID)
        }

        logger.info(
            "Deprovisioned agent in SPIRE",
            metadata: [
                "strato.agent.name": .string(agentName),
                "strato.agent.identity": .string(spiffeID),
                "workloadEntriesDeleted": .string("\(workloadDeleted)"),
                "nodeAliasesDeleted": .string("\(aliasesDeleted)"),
                "attestedAgentEvicted": .string(evicted ? "yes" : "no"),
            ])
    }

    /// Run a SPIRE cleanup call, treating `invalidArgument` as a benign no-op.
    ///
    /// A malformed SPIFFE ID filter (legacy agent names with characters the
    /// SPIFFE spec forbids, e.g. spaces) or an id that was never an attested
    /// agent (`DeleteAgent` on a node that never redeemed its join token) both
    /// surface as `invalidArgument` — there is provably nothing to remove, so
    /// failing the whole revocation would only strand the operator. Unreachable
    /// and other errors still propagate so callers fail closed.
    private func tolerateNothingToRemove<T>(
        _ nothing: T, _ operation: () async throws -> T
    ) async throws -> T {
        do {
            return try await operation()
        } catch let error as SPIREServerAPIError {
            guard case .invalidArgument(let detail) = error else { throw error }
            logger.warning(
                "SPIRE cleanup skipped nothing-to-remove target",
                metadata: ["detail": .string(detail)])
            return nothing
        }
    }

    /// Agent names become SPIFFE ID path segments; restrict them to the
    /// characters the SPIFFE spec allows there so a name can never alter the
    /// meaning of the ID (path separators, dot segments, …).
    static func isValidAgentName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        return name.allSatisfy { character in
            character.isASCII
                && (character.isLetter || character.isNumber || character == "-" || character == "_"
                    || character == ".")
        }
    }
}

// MARK: - Provisioning result

/// Non-secret server-selected facts for a prepared agent workload grant.
public struct SPIREAgentConfiguration: Sendable {
    public let spiffeID: String
    public let nodeID: String
    public let trustDomain: String
    public let serverAddress: String

    public init(
        spiffeID: String,
        nodeID: String,
        trustDomain: String,
        serverAddress: String
    ) {
        self.spiffeID = spiffeID
        self.nodeID = nodeID
        self.trustDomain = trustDomain
        self.serverAddress = serverAddress
    }
}

/// A freshly minted one-time node-attestation token.
public struct SPIREAgentJoinToken: Sendable {
    public let value: String
    public let expiresAt: Date

    public init(value: String, expiresAt: Date) {
        self.value = value
        self.expiresAt = expiresAt
    }
}

// MARK: - Configuration

public struct SPIRERegistrationConfig: Sendable {
    /// Trust domain for SPIFFE IDs.
    public let trustDomain: String

    /// Where the control plane reaches the SPIRE server registration API
    /// (`unix:///path/to/api.sock`, or `host:port` for a loopback dev bridge
    /// or — with `workloadAPISocketPath` set — the server's TLS endpoint).
    public let serverAPIAddress: SPIREServerAPIAddress

    /// Path to the SPIFFE Workload API socket of a local SPIRE agent. When
    /// set and the server API address is TCP, the client authenticates with
    /// mTLS using the control plane's own SVID — the only way to reach the
    /// admin API when the SPIRE server is across a network (Kubernetes). Nil
    /// keeps the plaintext unix-socket/loopback-bridge behavior (compose).
    public let workloadAPISocketPath: String?

    /// The SPIRE server address handed to nodes for attestation (host:port).
    public let serverPublicAddress: String

    /// Workload attestation selectors for strato-agent entries.
    public let agentSelectors: [SPIRESelector]

    /// TTL for issued X.509 SVIDs (seconds).
    public let svidTTLSeconds: Int

    public init(
        trustDomain: String,
        serverAPIAddress: SPIREServerAPIAddress,
        workloadAPISocketPath: String? = nil,
        serverPublicAddress: String,
        agentSelectors: [SPIRESelector],
        svidTTLSeconds: Int
    ) {
        self.trustDomain = trustDomain
        self.serverAPIAddress = serverAPIAddress
        self.workloadAPISocketPath = workloadAPISocketPath
        self.serverPublicAddress = serverPublicAddress
        self.agentSelectors = agentSelectors
        self.svidTTLSeconds = svidTTLSeconds
    }

    /// The host of an `EXTERNAL_HOSTNAME`, ready to have a port appended. An IPv6
    /// address keeps its brackets, or gets them if it came without.
    static func hostWithoutPort(_ external: String) -> String {
        let host = AgentController.sanitizedHost(external)
        if host.hasPrefix("[") {
            return host.firstIndex(of: "]").map { String(host[...$0]) } ?? "localhost"
        }
        guard host.count(where: { $0 == ":" }) < 2 else { return "[\(host)]" }
        return host.split(separator: ":").first.map(String.init) ?? "localhost"
    }

    /// Build from the environment, or nil when SPIRE registration is not
    /// configured (`SPIRE_ENABLED` unset/false, or no
    /// `SPIRE_SERVER_API_ADDRESS`). Throws when configured but invalid —
    /// starting up with silently-broken provisioning would surface as
    /// confusing 502s later.
    static func fromConfiguration(
        _ configuration: ControlPlaneConfiguration
    ) throws -> SPIRERegistrationConfig? {
        guard configuration.bool(.spireEnabled) == true else { return nil }
        guard let apiAddressString = configuration.string(.spireServerAPIAddress), !apiAddressString.isEmpty
        else { return nil }

        let apiAddress = try SPIREServerAPIAddress(parsing: apiAddressString)
        let trustDomain = configuration.requiredString(.spireTrustDomain)

        // SPIFFE Workload API socket of a local SPIRE agent, enabling the
        // mTLS admin path. Standard SPIFFE env var; both `unix:///path` and
        // bare `/path` forms are accepted.
        var workloadSocketPath: String?
        if let raw = configuration.string(.spiffeEndpointSocket), !raw.isEmpty {
            let path = raw.hasPrefix("unix://") ? String(raw.dropFirst("unix://".count)) : raw
            guard path.hasPrefix("/") else {
                throw SPIRERegistrationError.invalidConfiguration(
                    "SPIFFE_ENDPOINT_SOCKET must be an absolute unix socket path, got: \(raw)")
            }
            workloadSocketPath = path
        }

        // The address nodes dial for attestation. Falls back to the
        // externally visible control-plane host with SPIRE's conventional
        // node-API port, which matches the single-host compose deployment.
        let publicAddress: String
        if let configured = configuration.string(.spireServerPublicAddress), !configured.isEmpty {
            publicAddress = configured
        } else if let external = configuration.string(.externalHostname) {
            publicAddress = "\(Self.hostWithoutPort(external)):8085"
        } else {
            publicAddress = "localhost:8085"
        }

        let selectorsString = configuration.requiredString(.spireAgentSelectors)
        var selectors: [SPIRESelector] = []
        for part in selectorsString.split(separator: ",") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard let selector = SPIRESelector(string: trimmed) else {
                throw SPIRERegistrationError.invalidConfiguration(
                    "SPIRE_AGENT_SELECTORS entry is not type:value: \(trimmed)")
            }
            selectors.append(selector)
        }
        guard !selectors.isEmpty else {
            throw SPIRERegistrationError.invalidConfiguration("SPIRE_AGENT_SELECTORS must not be empty")
        }

        return SPIRERegistrationConfig(
            trustDomain: trustDomain,
            serverAPIAddress: apiAddress,
            workloadAPISocketPath: workloadSocketPath,
            serverPublicAddress: publicAddress,
            agentSelectors: selectors,
            svidTTLSeconds: configuration.int(.spireSVIDTTL)
        )
    }
}

// MARK: - Errors

public enum SPIRERegistrationError: Error, LocalizedError {
    case invalidAgentName(String)
    case invalidConfiguration(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAgentName(let name):
            return
                "Agent name '\(name)' cannot be used as a SPIFFE ID path segment (allowed: ASCII letters, digits, '-', '_', '.')"
        case .invalidConfiguration(let details):
            return "Invalid SPIRE registration configuration: \(details)"
        }
    }
}

// MARK: - Vapor Application Extension

extension Application {
    private struct SPIRERegistrationServiceKey: StorageKey {
        typealias Value = SPIRERegistrationService
    }

    public var spireRegistrationService: SPIRERegistrationService? {
        get { storage[SPIRERegistrationServiceKey.self] }
        set { setStorageValue(SPIRERegistrationServiceKey.self, to: newValue) }
    }

    /// Configure SPIRE workload-grant and join-token provisioning for agent
    /// enrollment. No-op unless `SPIRE_ENABLED=true` and
    /// `SPIRE_SERVER_API_ADDRESS` is set.
    public func configureSPIRERegistration() throws {
        guard let config = try SPIRERegistrationConfig.fromConfiguration(controlPlaneConfiguration) else {
            if controlPlaneConfiguration.bool(.spireEnabled) == true {
                logger.notice(
                    "SPIRE is enabled but SPIRE_SERVER_API_ADDRESS is not set; agent enrollments cannot be provisioned"
                )
            }
            return
        }

        let transportSecurity: SPIREServerAPITransportSecurity
        if let socketPath = config.workloadAPISocketPath, case .tcp = config.serverAPIAddress {
            transportSecurity = .mtls(
                identityProvider: WorkloadAPISVIDSource(socketPath: socketPath, logger: logger))
        } else {
            transportSecurity = .plaintext
        }

        let client = SPIREServerAPIClient(
            address: config.serverAPIAddress, transportSecurity: transportSecurity, logger: logger)
        spireRegistrationService = SPIRERegistrationService(api: client, config: config, logger: logger)

        var adminTransport = "plaintext"
        if case .mtls = transportSecurity { adminTransport = "mtls" }
        logger.info(
            "SPIRE registration provisioning configured",
            metadata: [
                "trustDomain": .string(config.trustDomain),
                "serverPublicAddress": .string(config.serverPublicAddress),
                "adminTransport": .string(adminTransport),
            ])
    }
}
