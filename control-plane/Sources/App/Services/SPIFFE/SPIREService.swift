import Foundation
import Vapor
import Crypto
import SPIFFEKit
import X509

// MARK: - SPIFFE Identity

public typealias SPIFFEIdentity = SPIFFEKit.SPIFFEIdentity

// MARK: - SPIRE Trust Bundle

public typealias SPIRETrustBundle = SPIFFEKit.SPIFFETrustBundle

// MARK: - SPIRE Service Errors

public enum SPIREServiceError: Error, LocalizedError {
    case notConfigured
    case trustBundleUnavailable
    case certificateValidationFailed(String)
    case spiffeIDExtractionFailed(String)
    case serverConnectionFailed(String)
    case invalidCertificate(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "SPIRE service is not configured"
        case .trustBundleUnavailable:
            return "Trust bundle is not available"
        case .certificateValidationFailed(let reason):
            return "Certificate validation failed: \(reason)"
        case .spiffeIDExtractionFailed(let reason):
            return "Failed to extract SPIFFE ID: \(reason)"
        case .serverConnectionFailed(let reason):
            return "Failed to connect to SPIRE Server: \(reason)"
        case .invalidCertificate(let reason):
            return "Invalid certificate: \(reason)"
        }
    }
}

// MARK: - SPIRE Service Configuration

public struct SPIREServiceConfig: Sendable {
    /// Whether SPIRE authentication is enabled
    public let enabled: Bool

    /// Expected trust domain for agents
    public let trustDomain: String

    /// URL of the SPIRE Server bundle endpoint
    public let bundleEndpointURL: String?

    /// Path to local trust bundle file (alternative to endpoint)
    public let trustBundlePath: String?

    /// How often to refresh the trust bundle (seconds)
    public let bundleRefreshInterval: TimeInterval

    public init(
        enabled: Bool = false,
        trustDomain: String = "strato.local",
        bundleEndpointURL: String? = nil,
        trustBundlePath: String? = nil,
        bundleRefreshInterval: TimeInterval = 300
    ) {
        self.enabled = enabled
        self.trustDomain = trustDomain
        self.bundleEndpointURL = bundleEndpointURL
        self.trustBundlePath = trustBundlePath
        self.bundleRefreshInterval = bundleRefreshInterval
    }

    /// Load configuration from the validated startup snapshot.
    static func fromConfiguration(_ configuration: ControlPlaneConfiguration) -> SPIREServiceConfig {
        return SPIREServiceConfig(
            enabled: configuration.bool(.spireEnabled),
            trustDomain: configuration.requiredString(.spireTrustDomain),
            bundleEndpointURL: configuration.string(.spireBundleEndpointURL),
            trustBundlePath: configuration.string(.spireTrustBundlePath),
            bundleRefreshInterval: configuration.double(.spireBundleRefreshInterval)
        )
    }
}

// MARK: - SPIRE Service

/// Service for managing SPIRE trust bundles and validating agent certificates
public actor SPIREService {
    private struct BundleEnvelope: Decodable {
        let keys: [BundleKey]
    }

    private struct BundleKey: Decodable {
        let use: String?
        let x5c: [String]?

        private enum CodingKeys: String, CodingKey {
            case use, x5c
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // A malformed or irrelevant field makes this key unusable, not the
            // whole versioned bundle. The envelope itself remains strict.
            use = try? container.decode(String.self, forKey: .use)
            x5c = try? container.decode([String].self, forKey: .x5c)
        }
    }

    private let config: SPIREServiceConfig
    private let logger: Logger
    private let httpClient: Client

    /// The configured trust domain's roots, from the configured file or
    /// endpoint. Nil until a load succeeds.
    private var trustBundle: SPIRETrustBundle?

    private var refreshTask: Task<Void, Never>?

    public init(
        config: SPIREServiceConfig,
        logger: Logger,
        httpClient: Client
    ) {
        self.config = config
        self.logger = logger
        self.httpClient = httpClient
    }

    /// Start the SPIRE service
    public func start() async throws {
        guard config.enabled else {
            logger.info("SPIRE authentication is disabled")
            return
        }

        logger.info(
            "Starting SPIRE service",
            metadata: [
                "trustDomain": .string(config.trustDomain),
                "bundleEndpointURL": .string(config.bundleEndpointURL ?? "none"),
                "trustBundlePath": .string(config.trustBundlePath ?? "none"),
            ])

        // Load the initial trust bundle. A missing bundle at startup is
        // tolerated rather than fatal: in Kubernetes the bundle ConfigMap is
        // published by SPIRE's k8sbundle notifier only after the SPIRE server
        // is up, which may be after this pod starts. Until a refresh succeeds,
        // certificate re-verification stays off and the XFCC path relies on
        // Envoy's own mTLS verification alone.
        do {
            try await refreshTrustBundle()
        } catch {
            logger.warning(
                "SPIRE trust bundle not yet available; certificate re-verification is disabled until a periodic refresh succeeds: \(error)"
            )
        }

        // Start periodic refresh
        startPeriodicRefresh()

        logger.info("SPIRE service started successfully")
    }

    /// Stop the SPIRE service
    public func stop() {
        refreshTask?.cancel()
        refreshTask = nil
        logger.info("SPIRE service stopped")
    }

    /// Check if SPIRE authentication is enabled
    public var isEnabled: Bool {
        config.enabled
    }

    /// The trust domain agents are expected to present identities from.
    public var trustDomain: String {
        config.trustDomain
    }

    /// The configured trust domain's bundle.
    public func getTrustBundle() throws -> SPIRETrustBundle {
        guard let trustBundle else {
            throw SPIREServiceError.trustBundleUnavailable
        }
        return trustBundle
    }

    /// Whether a trust bundle has been loaded and chain verification is
    /// possible. Callers use this to decide whether to re-verify a forwarded
    /// certificate at all.
    public var hasTrustBundle: Bool {
        trustBundle != nil
    }

    /// Validate a client certificate (chain) and extract the SPIFFE ID.
    ///
    /// The PEM may contain the leaf alone or the leaf followed by intermediates
    /// (leaf first, as Envoy forwards them in the XFCC `Chain=` field).
    ///
    /// The identity must belong to the configured trust domain, whose roots are
    /// the only ones held: a certificate naming any other domain is refused
    /// even if this domain's CA signed it.
    /// - Parameter certificatePEM: The client certificate (chain) in PEM format
    /// - Returns: The validated identity.
    public func validateCertificate(_ certificatePEM: String) async throws -> SPIFFEIdentity {
        guard config.enabled else {
            throw SPIREServiceError.notConfigured
        }

        guard let bundle = trustBundle else {
            throw SPIREServiceError.trustBundleUnavailable
        }

        let pemBlocks = parsePEMCertificates(certificatePEM)
        guard let leafPEM = pemBlocks.first else {
            throw SPIREServiceError.invalidCertificate("No certificate found in PEM input")
        }

        let leaf: Certificate
        let intermediates: [Certificate]
        do {
            leaf = try Certificate(pemEncoded: leafPEM)
            intermediates = try pemBlocks.dropFirst().map { try Certificate(pemEncoded: $0) }
        } catch {
            throw SPIREServiceError.invalidCertificate("Failed to parse certificate: \(error)")
        }

        let claimedID = try extractSPIFFEID(from: leaf)

        guard claimedID.trustDomain == config.trustDomain else {
            throw SPIREServiceError.certificateValidationFailed(
                "No trust bundle for trust domain \(claimedID.trustDomain)"
            )
        }

        let roots: [Certificate]
        do {
            roots = try bundle.x509Authorities.map { try Certificate(pemEncoded: $0) }
        } catch {
            throw SPIREServiceError.invalidCertificate("Failed to parse trust bundle: \(error)")
        }

        var verifier = Verifier(rootCertificates: CertificateStore(roots)) {
            RFC5280Policy()
        }
        let result = await verifier.validate(
            leaf: leaf, intermediates: CertificateStore(intermediates))

        guard case .validCertificate = result else {
            throw SPIREServiceError.certificateValidationFailed(
                "Certificate does not chain to the \(claimedID.trustDomain) trust bundle: \(result)"
            )
        }

        logger.debug(
            "Certificate validated successfully",
            metadata: [
                "strato.agent.identity": .string(claimedID.uri),
                "trustDomain": .string(claimedID.trustDomain),
            ])

        return claimedID
    }

    /// Validate that a SPIFFE ID represents a valid agent
    /// - Parameter spiffeID: The SPIFFE identity to validate
    /// - Returns: The agent ID if valid
    public func validateAgentIdentity(_ spiffeID: SPIFFEIdentity) async throws -> String {
        guard spiffeID.trustDomain == config.trustDomain else {
            throw SPIREServiceError.certificateValidationFailed(
                "Unknown trust domain: \(spiffeID.trustDomain)"
            )
        }

        guard spiffeID.isAgent else {
            throw SPIREServiceError.certificateValidationFailed(
                "SPIFFE ID is not an agent identity: \(spiffeID.uri)"
            )
        }

        guard let agentID = spiffeID.agentID, !agentID.isEmpty else {
            throw SPIREServiceError.certificateValidationFailed(
                "Invalid agent ID in SPIFFE ID: \(spiffeID.uri)"
            )
        }

        return agentID
    }

    // MARK: - Private Methods

    private func refreshTrustBundle() async throws {
        if let bundlePath = config.trustBundlePath {
            try await loadTrustBundleFromFile(bundlePath)
        } else if let bundleURL = config.bundleEndpointURL {
            try await fetchTrustBundleFromEndpoint(bundleURL)
        } else {
            logger.warning("No trust bundle source configured")
        }
    }

    private func loadTrustBundleFromFile(_ path: String) async throws {
        logger.debug("Loading trust bundle from file", metadata: ["path": .string(path)])

        guard FileManager.default.fileExists(atPath: path) else {
            throw SPIREServiceError.trustBundleUnavailable
        }

        let pem = try String(contentsOfFile: path, encoding: .utf8)
        let certificates = parsePEMCertificates(pem)

        guard !certificates.isEmpty else {
            throw SPIREServiceError.trustBundleUnavailable
        }

        let newSequence = (trustBundle?.sequenceNumber ?? 0) + 1
        trustBundle = SPIRETrustBundle(
            trustDomain: config.trustDomain,
            x509Authorities: certificates,
            sequenceNumber: newSequence
        )

        logger.info(
            "Trust bundle loaded from file",
            metadata: [
                "certificateCount": .stringConvertible(certificates.count),
                "sequenceNumber": .stringConvertible(newSequence),
            ])
    }

    private func fetchTrustBundleFromEndpoint(_ urlString: String) async throws {
        logger.debug("Fetching trust bundle from endpoint", metadata: ["url": .string(urlString)])

        // Validate URL format
        guard urlString.hasPrefix("http://") || urlString.hasPrefix("https://") else {
            throw SPIREServiceError.serverConnectionFailed(
                "Invalid bundle endpoint URL: must start with http:// or https://")
        }

        let url = URI(string: urlString)

        do {
            let response = try await httpClient.get(url)

            guard response.status == .ok else {
                throw SPIREServiceError.serverConnectionFailed("HTTP \(response.status.code)")
            }

            guard let body = response.body else {
                throw SPIREServiceError.serverConnectionFailed("Empty response body")
            }

            let bundleData = Data(buffer: body)
            let certificates = try Self.parseTrustBundleCertificates(bundleData)

            guard !certificates.isEmpty else {
                throw SPIREServiceError.trustBundleUnavailable
            }

            let newSequence = (trustBundle?.sequenceNumber ?? 0) + 1
            trustBundle = SPIRETrustBundle(
                trustDomain: config.trustDomain,
                x509Authorities: certificates,
                sequenceNumber: newSequence
            )

            logger.info(
                "Trust bundle fetched from endpoint",
                metadata: [
                    "certificateCount": .stringConvertible(certificates.count),
                    "sequenceNumber": .stringConvertible(newSequence),
                ])
        } catch let error as SPIREServiceError {
            throw error
        } catch {
            throw SPIREServiceError.serverConnectionFailed(error.localizedDescription)
        }
    }

    /// Decode the narrow SPIFFE bundle fields this service consumes. Unknown
    /// bundle and key fields are ignored by Codable for forward compatibility.
    static func parseTrustBundleCertificates(_ data: Data) throws -> [String] {
        guard let bundle = try? JSONDecoder().decode(BundleEnvelope.self, from: data) else {
            throw SPIREServiceError.serverConnectionFailed("Invalid bundle format")
        }
        return bundle.keys
            .filter { $0.use == "x509-svid" }
            .flatMap { $0.x5c ?? [] }
            .map { certificate in
                "-----BEGIN CERTIFICATE-----\n\(certificate)\n-----END CERTIFICATE-----"
            }
    }

    private func startPeriodicRefresh() {
        refreshTask = Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(config.bundleRefreshInterval))
                    try await withBackgroundSpan("trust bundle refresh") { try await refreshTrustBundle() }
                } catch {
                    if !Task.isCancelled {
                        logger.error("Failed to refresh trust bundle: \(error)")
                    }
                }
            }
        }
    }

    private func extractSPIFFEID(from certificate: Certificate) throws -> SPIFFEIdentity {
        let san: SubjectAlternativeNames?
        do {
            san = try certificate.extensions.subjectAlternativeNames
        } catch {
            throw SPIREServiceError.spiffeIDExtractionFailed(
                "Failed to parse Subject Alternative Name extension: \(error)")
        }

        for name in san ?? SubjectAlternativeNames() {
            if case .uniformResourceIdentifier(let uri) = name,
                let spiffeID = SPIFFEIdentity(uri: uri)
            {
                return spiffeID
            }
        }

        throw SPIREServiceError.spiffeIDExtractionFailed(
            "Certificate has no SAN URI entry with a SPIFFE ID"
        )
    }

    private func parsePEMCertificates(_ pem: String) -> [String] {
        var certificates: [String] = []
        var current = ""
        var inCertificate = false

        for line in pem.components(separatedBy: .newlines) {
            if line.contains("-----BEGIN CERTIFICATE-----") {
                inCertificate = true
                current = line + "\n"
            } else if line.contains("-----END CERTIFICATE-----") {
                current += line + "\n"
                certificates.append(current)
                current = ""
                inCertificate = false
            } else if inCertificate {
                current += line + "\n"
            }
        }

        return certificates
    }
}

// MARK: - Vapor Application Extension

extension Application {
    private struct SPIREServiceKey: StorageKey {
        typealias Value = SPIREService
    }

    public var spireService: SPIREService? {
        get { storage[SPIREServiceKey.self] }
        set { setStorageValue(SPIREServiceKey.self, to: newValue) }
    }

    /// Configure SPIRE service
    public func configureSPIRE() async throws {
        let config = SPIREServiceConfig.fromConfiguration(controlPlaneConfiguration)

        guard config.enabled else {
            logger.info("SPIRE authentication is disabled")
            return
        }

        let service = SPIREService(
            config: config,
            logger: logger,
            httpClient: client
        )

        try await service.start()
        spireService = service

        logger.info("SPIRE service configured and started")
    }
}
