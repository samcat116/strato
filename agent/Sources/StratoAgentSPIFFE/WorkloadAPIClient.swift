import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import GRPCProtobuf
import Logging
import SPIFFEKit
import SPIFFEVerification

// MARK: - Workload API SPIFFE Client

/// SPIFFE client that speaks the SPIFFE Workload API (gRPC over a Unix domain
/// socket) to a local SPIRE agent. The streaming `FetchX509SVID` RPC delivers
/// the SVID with its trust bundles, and then rotated SVIDs, which
/// `watchX509SVID()` surfaces to the `SVIDManager`.
public actor WorkloadAPISPIFFEClient: SPIFFEClientProtocol {
    private let socketPath: String
    private let logger: Logger

    /// Delay between reconnection attempts when the watch stream fails or ends.
    private let watchRetryDelay: Duration

    /// Default Workload API socket path
    public static let defaultSocketPath = "/var/run/spire/sockets/workload.sock"

    /// Every Workload API call must carry this metadata per the SPIFFE spec;
    /// servers reject calls without it.
    private static let securityMetadata: Metadata = ["workload.spiffe.io": "true"]

    private static let fetchX509SVIDDescriptor = MethodDescriptor(
        service: ServiceDescriptor(fullyQualifiedService: "SpiffeWorkloadAPI"),
        method: "FetchX509SVID"
    )

    /// Initialize with socket path
    /// - Parameters:
    ///   - socketPath: Path to SPIRE Workload API Unix socket
    ///   - logger: Logger instance
    ///   - watchRetryDelay: Delay before re-dialing after a broken watch stream
    public init(
        socketPath: String = defaultSocketPath,
        logger: Logger,
        watchRetryDelay: Duration = .seconds(5)
    ) {
        self.socketPath = socketPath
        self.logger = logger
        self.watchRetryDelay = watchRetryDelay
    }

    public func fetchX509SVID() async throws -> X509SVID {
        logger.debug(
            "Fetching X.509 SVID from Workload API",
            metadata: [
                "socketPath": .string(socketPath)
            ])

        let svid = try await withWorkloadAPIClient(socketPath: socketPath) { client in
            try await client.serverStreaming(
                request: ClientRequest(message: Workload_X509SVIDRequest(), metadata: Self.securityMetadata),
                descriptor: Self.fetchX509SVIDDescriptor,
                serializer: ProtobufSerializer<Workload_X509SVIDRequest>(),
                deserializer: ProtobufDeserializer<Workload_X509SVIDResponse>(),
                options: .defaults
            ) { response in
                // The RPC is a long-lived stream; the first message carries the
                // current SVID set. Convert it and drop the stream.
                for try await message in response.messages {
                    return try WorkloadAPIConversion.makeSVID(from: message)
                }
                throw SPIFFEError.workloadAPIUnavailable("Workload API stream ended without delivering an SVID")
            }
        }

        logger.info(
            "Fetched X.509 SVID from Workload API",
            metadata: [
                "strato.agent.identity": .string(svid.spiffeID.uri),
                "expiresAt": .string(svid.expiresAt.description),
            ])

        return svid
    }

    nonisolated public func watchX509SVID() -> AsyncStream<X509SVID> {
        AsyncStream { continuation in
            let task = Task {
                await self.runWatch(continuation: continuation)
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func close() async {
        // Fetches and watches use per-call scoped connections that are torn
        // down when their task ends (watch tasks via stream termination), so
        // there is no persistent connection state to release here.
        logger.info("Workload API SPIFFE client closed")
    }

    // MARK: - Private

    /// Consume the FetchX509SVID stream indefinitely, yielding every SVID update
    /// (including the initial one) and re-dialing with a delay whenever the
    /// stream ends or fails. Runs until the consumer cancels the stream.
    private func runWatch(continuation: AsyncStream<X509SVID>.Continuation) async {
        while !Task.isCancelled {
            do {
                try await withWorkloadAPIClient(socketPath: socketPath) { client in
                    try await client.serverStreaming(
                        request: ClientRequest(
                            message: Workload_X509SVIDRequest(), metadata: Self.securityMetadata),
                        descriptor: Self.fetchX509SVIDDescriptor,
                        serializer: ProtobufSerializer<Workload_X509SVIDRequest>(),
                        deserializer: ProtobufDeserializer<Workload_X509SVIDResponse>(),
                        options: .defaults
                    ) { response in
                        for try await message in response.messages {
                            let svid = try WorkloadAPIConversion.makeSVID(from: message)
                            self.logger.info(
                                "Received SVID update from Workload API",
                                metadata: [
                                    "strato.agent.identity": .string(svid.spiffeID.uri),
                                    "expiresAt": .string(svid.expiresAt.description),
                                ])
                            continuation.yield(svid)
                        }
                    }
                }
                logger.warning("Workload API SVID stream ended; reconnecting")
            } catch {
                if !Task.isCancelled {
                    logger.error("Error watching Workload API SVID stream: \(error)")
                }
            }

            do {
                try await Task.sleep(for: watchRetryDelay)
            } catch {
                break  // cancelled
            }
        }
        continuation.finish()
    }

    /// Run `body` against a gRPC client connected to the Workload API socket,
    /// tearing the connection down when it returns.
    private func withWorkloadAPIClient<Result: Sendable>(
        socketPath: String,
        _ body: @Sendable @escaping (GRPCClient<HTTP2ClientTransport.Posix>) async throws -> Result
    ) async throws -> Result {
        try await SPIFFEUnixGRPC.withClient(socketPath: socketPath, body)
    }
}

// MARK: - Proto -> SPIFFE type conversion

/// Conversion from Workload API protobuf messages (DER) to the PEM-based SPIFFE
/// types used by the rest of the agent.
enum WorkloadAPIConversion {
    /// Convert an X509SVIDResponse to the agent's X509SVID type. When the
    /// workload is entitled to multiple identities the first is used, matching
    /// the SPIFFE spec's definition of the default identity.
    static func makeSVID(from response: Workload_X509SVIDResponse) throws -> X509SVID {
        guard let proto = response.svids.first else {
            throw SPIFFEError.noSVIDAvailable
        }

        guard let spiffeID = SPIFFEIdentity(uri: proto.spiffeID) else {
            throw SPIFFEError.invalidSPIFFEID(proto.spiffeID)
        }

        let material: WorkloadSVIDMaterial
        do {
            material = try WorkloadSVIDMaterial(proto)
        } catch {
            throw SPIFFEError.parseError(error.description)
        }

        return X509SVID(
            spiffeID: spiffeID,
            certificateChain: material.certificateChain,
            privateKey: material.privateKey,
            trustBundle: material.trustBundle,
            federatedBundles: try makeFederatedBundles(from: response),
            expiresAt: material.expiresAt,
            hint: proto.hint.isEmpty ? nil : proto.hint
        )
    }

    /// The response's `federated_bundles` — roots for the foreign trust
    /// domains the SVID's entry federates with — as PEM, keyed by bare trust
    /// domain name.
    ///
    /// The map lives on the *response*, not on the individual SVID: SPIRE
    /// sends the union of the federated bundles across every SVID in the
    /// response, so it is read once here alongside the default identity.
    ///
    /// Keys arrive as trust domain SPIFFE IDs (`spiffe://strato.local`) and
    /// are normalized to bare names so lookups can be keyed off a parsed
    /// `SPIFFEIdentity.trustDomain`; a key that does not parse is kept
    /// verbatim.
    static func makeFederatedBundles(from response: Workload_X509SVIDResponse) throws -> [String: [String]] {
        var bundles: [String: [String]] = [:]
        for (trustDomainID, der) in response.federatedBundles {
            let trustDomain = SPIFFEIdentity(uri: trustDomainID)?.trustDomain ?? trustDomainID
            bundles[trustDomain] = try bundleCertificates(der)
        }
        return bundles
    }

    static func bundleCertificates(_ der: Data) throws -> [String] {
        do {
            return try SPIFFEPEM.certificates(concatenatedDER: der)
        } catch {
            throw SPIFFEError.parseError(error.description)
        }
    }
}
