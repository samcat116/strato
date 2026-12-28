import AsyncHTTPClient
import Foundation
import Logging
import NIOCore
import NIOFileSystem
import NIOPosix
import NIOSSL
import StratoShared

/// Downloads control-plane artifacts over mTLS, presenting the agent's SPIFFE
/// SVID as the client certificate (issue #493).
///
/// Image and artifact download URLs arrive as control-plane-relative paths and
/// resolve to the Envoy mTLS listener the agent already dials — the same
/// listener that carries the WebSocket. `URLSession` cannot present a NIOSSL
/// client certificate, so these fetches go through AsyncHTTPClient configured
/// with the SVID-backed TLS configuration.
///
/// The TLS configuration is looked up per download rather than captured at
/// construction: SVIDs rotate on the order of an hour, downloads are rare
/// (cold image fetches, agent updates), and a fresh short-lived client per
/// download is the simplest way to never present an expired certificate.
public struct MTLSArtifactDownloader: Sendable {
    /// Supplies the current SVID-backed client TLS configuration. Throws when
    /// no SVID is available yet.
    public typealias TLSConfigurationProvider = @Sendable () async throws -> TLSConfiguration

    /// Decides whether a connection's server is the one this downloader may
    /// talk to. Called once the TLS handshake is over and before any request
    /// is sent; a failed future refuses the connection.
    ///
    /// The TLS configuration cannot do this itself. SVIDs carry no host name,
    /// so the handshake only proves that the server holds some certificate of
    /// the trust domain, and every other agent holds one too. Whoever answers
    /// these requests decides what this host runs, including the agent binary
    /// it updates to, so the server has to be the control plane and nobody
    /// else (STR-485).
    public typealias ServerVerifier = @Sendable (any Channel) -> EventLoopFuture<Void>

    /// The budgets one download attempt runs under. Injectable so tests can
    /// drive the failure paths without waiting out production values.
    public struct Timeouts: Sendable {
        /// Ceiling on establishing the connection. Must be set explicitly:
        /// AsyncHTTPClient leaves `timeout.connect` nil by default and the
        /// connection pool then falls back to 30s, so even a refused
        /// connection to a restarting Envoy takes half a minute to surface —
        /// long enough to stall a reconcile lane before our own retry loop
        /// gets a look at it.
        public var connect: TimeAmount
        /// Idle ceiling between body chunks. Without it the only bound on a
        /// connection that stays open but stops delivering bytes is `request`,
        /// which would park a reconcile lane for half a day and starve the
        /// retry loop that exists precisely to recover from this. Long enough
        /// that a control plane pulling a cold object out of S3 is never
        /// mistaken for a stall.
        public var read: TimeAmount
        /// Whole-request ceiling: keeps a wedged transfer from pinning a
        /// reconcile lane forever while still clearing any realistic multi-GB
        /// image pull. A duration, not a deadline — the deadline is computed
        /// per request, or a long-lived agent would eventually hold one that
        /// is already in the past.
        public var request: TimeAmount

        public init(connect: TimeAmount, read: TimeAmount, request: TimeAmount) {
            self.connect = connect
            self.read = read
            self.request = request
        }

        public static let production = Timeouts(
            connect: .seconds(10), read: .minutes(2), request: .hours(12))

        /// Budgets for the desired-state long-poll (STR-146). A parked poll
        /// delivers no bytes at all until the control plane decides to answer,
        /// so `read` — an *idle* ceiling — has to clear the server's whole hold
        /// window or the client kills its own request every time nothing
        /// changed. Both values are the server's 45s window plus headroom for
        /// the assembly that follows a doorbell; `request` is the outer bound
        /// for the same reason.
        ///
        /// Deliberately not `production`: sharing that profile would work today
        /// (2 minutes clears 45 seconds) and break silently the moment either
        /// value moved, with the symptom being a poll loop that hammers the
        /// control plane rather than an error.
        public static let longPoll = Timeouts(
            connect: .seconds(10), read: .seconds(75), request: .seconds(90))
    }

    let tlsConfigurationProvider: TLSConfigurationProvider
    let verifyServer: ServerVerifier
    let logger: Logger
    let timeouts: Timeouts

    public init(
        tlsConfigurationProvider: @escaping TLSConfigurationProvider,
        verifyServer: @escaping ServerVerifier,
        logger: Logger,
        timeouts: Timeouts = .production
    ) {
        self.tlsConfigurationProvider = tlsConfigurationProvider
        self.verifyServer = verifyServer
        self.logger = logger
        self.timeouts = timeouts
    }

    /// One download attempt's failure, classified for the retry loops above:
    /// network-level and server-side (5xx/408/429) failures are transient;
    /// anything else won't change within the operation.
    public struct DownloadFailure: Error, CustomStringConvertible {
        public let reason: String
        public let isTransient: Bool
        public var description: String { reason }
    }

    /// Whether `url` and `base` name the same scheme/host/port origin — the
    /// test that decides whether an agent-update artifact is control-plane
    /// hosted (and so must present the SVID) or an external release URL.
    ///
    /// Ports are compared after filling in the scheme default, because
    /// `URL.port` is nil for an implied port. Comparing raw values would read
    /// `https://cp.example` and `https://cp.example:443/artifact` as different
    /// origins, and the artifact would then be fetched with no client
    /// certificate and rejected.
    public static func targetsOrigin(_ url: URL, of base: String) -> Bool {
        guard let baseURL = URL(string: base) else { return false }
        guard let scheme = url.scheme?.lowercased(), scheme == baseURL.scheme?.lowercased() else {
            return false
        }
        // Both hosts nil (a `file://` override) is deliberately not a match.
        guard let host = url.host?.lowercased(), host == baseURL.host?.lowercased() else {
            return false
        }
        return effectivePort(of: url, scheme: scheme) == effectivePort(of: baseURL, scheme: scheme)
    }

    private static func effectivePort(of url: URL, scheme: String) -> Int? {
        if let port = url.port { return port }
        switch scheme {
        case "http", "ws": return 80
        case "https", "wss": return 443
        default: return nil
        }
    }

    /// `ImageCacheService.Fetcher` adapter: fetch `url` to a file in `directory`
    /// whose ownership passes to the caller, translating failures into the
    /// cache's transient/permanent vocabulary.
    @Sendable
    public func fetchToTemporaryFile(url: URL, in directory: URL) async throws -> URL {
        let temporaryPath = directory.appendingPathComponent("strato-artifact-" + UUID().uuidString).path
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await stream(url: url, to: temporaryPath)
        } catch let failure as DownloadFailure {
            try? FileManager.default.removeItem(atPath: temporaryPath)
            if failure.isTransient {
                throw ImageCacheService.TransientDownloadFailure(reason: failure.reason)
            }
            throw ImageCacheError.downloadFailed(failure.reason)
        } catch {
            try? FileManager.default.removeItem(atPath: temporaryPath)
            throw error
        }
        return URL(fileURLWithPath: temporaryPath)
    }

    /// `AgentUpdater.Downloader` adapter: download `url` into `destination`.
    /// The updater runs its own single attempt with checksum verification, so
    /// transient/permanent classification collapses into its failure reason.
    @Sendable
    public func downloadArtifact(url: URL, to destination: String) async throws {
        do {
            try await stream(url: url, to: destination)
        } catch let failure as DownloadFailure {
            throw AgentUpdateError.downloadFailed(failure.reason)
        }
    }

    /// `SnapshotArtifactTransfer.FileDownloader` adapter: stream `url` to
    /// `destinationPath`. The transfer layer stages, checksum-verifies, and
    /// publishes, so partial bytes on failure are its concern; failures
    /// surface as `DownloadFailure` with the transient flag intact. The file is
    /// sparse where the artifact is empty.
    @Sendable
    public func downloadSnapshotArtifact(url: URL, to destinationPath: String) async throws {
        try await stream(url: url, to: destinationPath, sparse: true)
    }

    /// `SnapshotArtifactTransfer.FileUploader` adapter (issue #428): one mTLS
    /// PUT streaming the file at `sourcePath` as the request body in bounded
    /// memory — snapshot memory files are guest-RAM-sized and must never pass
    /// through agent memory whole. Same per-call client construction as
    /// downloads, for the same SVID-rotation reason.
    @Sendable
    public func uploadFile(url: URL, fromFile sourcePath: String) async throws {
        try await withClient(purpose: "upload") { client in
            try await uploadWithClient(client, url: url, sourcePath: sourcePath)
        }
    }

    private func uploadWithClient(_ client: HTTPClient, url: URL, sourcePath: String) async throws {
        let size: Int64
        do {
            guard let info = try await FileSystem.shared.info(forFileAt: FilePath(sourcePath)) else {
                throw DownloadFailure(reason: "no file at \(sourcePath)", isTransient: false)
            }
            size = info.size
        } catch let failure as DownloadFailure {
            throw failure
        } catch {
            throw DownloadFailure(reason: "could not stat \(sourcePath): \(error)", isTransient: false)
        }

        do {
            try await FileSystem.shared.withFileHandle(forReadingAt: FilePath(sourcePath)) { handle in
                var request = HTTPClientRequest(url: url.absoluteString)
                request.method = .PUT
                request.headers.add(name: "Content-Type", value: "application/octet-stream")
                request.body = .stream(handle.readChunks(), length: .known(size))

                let response: HTTPClientResponse
                do {
                    response = try await client.execute(
                        request, deadline: .now() + timeouts.request, logger: logger)
                } catch {
                    throw DownloadFailure(reason: "upload request failed: \(error)", isTransient: true)
                }
                guard (200..<300).contains(response.status.code) else {
                    let transient =
                        response.status.code >= 500 || response.status.code == 408
                        || response.status.code == 429
                    throw DownloadFailure(
                        reason: "upload rejected: HTTP \(response.status.code)", isTransient: transient)
                }
            }
        } catch let failure as DownloadFailure {
            throw failure
        } catch {
            throw DownloadFailure(reason: "upload stream failed: \(error)", isTransient: true)
        }
    }

    /// `DesiredStatePoller.Fetcher` adapter (STR-146): one mTLS GET that the
    /// control plane may park for its hold window before answering.
    ///
    /// Unlike the streaming adapters this buffers the whole body — a
    /// desired-state sync is one Protobuf envelope sized by the agent's own
    /// workload count, not a multi-gigabyte image — and returns `304` as an
    /// ordinary outcome rather than a failure, because "nothing changed" is
    /// the *expected* answer for a converged agent.
    ///
    /// `maximumBodyBytes` is a guard against a malformed or hostile response
    /// filling agent memory; it is far above any real sync.
    @Sendable
    public func poll(url: URL, ifNoneMatch: String?, inventorySessionID: String, maximumBodyBytes: Int = 64 << 20)
        async throws
        -> DesiredStatePollResponse
    {
        try await withClient(purpose: "poll") { client in
            try await pollWithClient(
                client, url: url, ifNoneMatch: ifNoneMatch, inventorySessionID: inventorySessionID,
                maximumBodyBytes: maximumBodyBytes)
        }
    }

    /// Placement-checked guest JWT-SVID minting through the control plane's
    /// existing agent-mTLS route (STR-57). The response is tiny and bounded;
    /// bearer tokens are returned to the caller only and never logged here.
    @Sendable
    public func mintGuestIdentity(
        controlPlaneBaseURL: String,
        vmId: UUID,
        audience: String,
        ttlSeconds: Int
    ) async throws -> GuestJWTSVIDResponse {
        guard
            let url = URL(
                string: controlPlaneBaseURL + "/agent/vms/\(vmId.uuidString)/jwt-svid")
        else {
            throw DownloadFailure(reason: "invalid control-plane URL", isTransient: false)
        }

        return try await withClient(readTimeout: .seconds(10), purpose: "guest identity minting") {
            client in
            var request = HTTPClientRequest(url: url.absoluteString)
            request.method = .POST
            request.headers.add(name: "Content-Type", value: "application/json")
            let encoded = try WireProtocol.makeEncoder().encode(
                GuestJWTSVIDRequest(audiences: [audience], ttlSeconds: ttlSeconds))
            var buffer = ByteBufferAllocator().buffer(capacity: encoded.count)
            buffer.writeBytes(encoded)
            request.body = .bytes(buffer)

            let response = try await client.execute(
                request, deadline: .now() + .seconds(15), logger: logger)
            guard response.status == .ok else {
                let transient =
                    response.status.code >= 500 || response.status.code == 408
                    || response.status.code == 429
                throw DownloadFailure(
                    reason: "guest identity mint rejected: HTTP \(response.status.code)",
                    isTransient: transient)
            }
            let body = try await response.body.collect(upTo: 64 * 1024)
            return try WireProtocol.makeDecoder().decode(
                GuestJWTSVIDResponse.self, from: Data(body.readableBytesView))
        }
    }

    /// An answer other than a certificate. The caller needs the status, which
    /// decides whether the guest may keep the certificate it has.
    public struct GuestCertificateRefusal: Error, Equatable, CustomStringConvertible {
        public let status: Int
        public let reason: String

        public init(status: Int, reason: String) {
            self.status = status
            self.reason = reason
        }

        public var description: String { "HTTP \(status): \(reason)" }
    }

    /// An answer arrived and said that all is well, but can't be decoded.
    public struct UnreadableGuestCertificate: Error, CustomStringConvertible {
        public let description: String
    }

    /// Get or renew the certificate of a guest that is placed here (STR-167).
    public func issueGuestCertificate(
        controlPlaneBaseURL: String, collection: String, guestID: UUID, request body: GuestCertificateRequest
    ) async throws -> GuestCertificateResponse {
        let url = controlPlaneBaseURL + "/agent/\(collection)/\(guestID.uuidString)/x509-svid"
        return try await withClient(readTimeout: .seconds(20), purpose: "guest certificate") { client in
            var request = HTTPClientRequest(url: url)
            request.method = .POST
            request.headers.add(name: "Content-Type", value: "application/json")
            request.body = .bytes(ByteBuffer(bytes: try WireProtocol.makeEncoder().encode(body)))

            let response = try await client.execute(request, deadline: .now() + .seconds(30), logger: logger)
            let answer = Data(try await response.body.collect(upTo: 256 * 1024).readableBytesView)
            guard response.status == .ok else {
                struct Problem: Decodable { let reason: String }
                throw GuestCertificateRefusal(
                    status: Int(response.status.code),
                    reason: (try? JSONDecoder().decode(Problem.self, from: answer))?.reason
                        ?? response.status.reasonPhrase)
            }
            do {
                return try WireProtocol.makeDecoder().decode(GuestCertificateResponse.self, from: answer)
            } catch {
                // The error's text could hold parts of the answer.
                throw UnreadableGuestCertificate(description: "Unreadable answer: \(type(of: error))")
            }
        }
    }

    /// CP-only validation: the guest VMM may already be paused.
    public func validateSandboxIdleAdmission(
        controlPlaneBaseURL: String, sandboxId: UUID,
        fence: SandboxAutomaticSuspensionFence
    ) async throws {
        let url = controlPlaneBaseURL + "/agent/sandboxes/\(sandboxId.uuidString)/idle-admission"
        try await withClient(readTimeout: .seconds(5), purpose: "sandbox idle admission") { client in
            var request = HTTPClientRequest(url: url)
            request.method = .POST
            request.headers.add(name: "Content-Type", value: "application/json")
            let bytes = try WireProtocol.makeEncoder().encode(fence)
            var buffer = ByteBufferAllocator().buffer(capacity: bytes.count)
            buffer.writeBytes(bytes)
            request.body = .bytes(buffer)
            let response = try await client.execute(request, deadline: .now() + .seconds(10), logger: logger)
            guard response.status == .noContent else {
                throw DownloadFailure(reason: "sandbox idle admission rejected", isTransient: false)
            }
        }
    }

    private func pollWithClient(
        _ client: HTTPClient, url: URL, ifNoneMatch: String?, inventorySessionID: String, maximumBodyBytes: Int
    ) async throws -> DesiredStatePollResponse {
        var request = HTTPClientRequest(url: url.absoluteString)
        request.headers.add(name: "Accept", value: AgentTransport.desiredStateContentType)
        request.headers.add(name: AgentProtocolCompatibility.sessionHeader, value: inventorySessionID)
        request.headers.add(
            name: AgentUpdateBridgeResponse.wireVersionHeader, value: String(AgentProtocolCompatibility.major))
        if let ifNoneMatch {
            request.headers.add(name: "If-None-Match", value: ifNoneMatch)
        }

        let response: HTTPClientResponse
        do {
            response = try await client.execute(
                request, deadline: .now() + timeouts.request, logger: logger)
        } catch {
            throw DownloadFailure(reason: "poll request failed: \(error)", isTransient: true)
        }

        let etag = response.headers.first(name: "ETag")
        guard
            response.status == .ok || response.status == .notModified
        else {
            let transient =
                response.status.code >= 500 || response.status.code == 408 || response.status.code == 429
            throw DownloadFailure(
                reason: "poll rejected: HTTP \(response.status.code)", isTransient: transient)
        }
        guard response.status == .ok else {
            return DesiredStatePollResponse(status: response.status.code, etag: etag, body: Data())
        }

        guard
            response.headers.first(name: "Content-Type")?.split(separator: ";").first?
                .trimmingCharacters(in: .whitespaces).lowercased() == AgentTransport.desiredStateContentType
        else {
            throw DownloadFailure(reason: "poll returned an unsupported content type", isTransient: false)
        }

        do {
            let buffer = try await response.body.collect(upTo: maximumBodyBytes)
            return DesiredStatePollResponse(
                status: response.status.code, etag: etag, body: Data(buffer.readableBytesView))
        } catch {
            throw DownloadFailure(reason: "poll body read failed: \(error)", isTransient: true)
        }
    }

    /// The core download: one mTLS GET streamed to `destinationPath` in
    /// bounded memory. The destination holds partial bytes on failure — every
    /// caller stages into a private path and verifies a checksum before
    /// publishing, so cleanup-on-error is their concern, not a correctness one.
    private func stream(url: URL, to destinationPath: String, sparse: Bool = false) async throws {
        try await withClient(purpose: "download") { client in
            try await streamWithClient(client, url: url, to: destinationPath, sparse: sparse)
        }
    }

    /// Builds a short-lived client from the current SVID, runs one operation,
    /// and always shuts the client down. Looking up TLS per call is what lets
    /// long-running agents pick up rotated credentials without mutable client
    /// state.
    private func withClient<T>(
        readTimeout: TimeAmount? = nil,
        purpose: String,
        _ operation: (HTTPClient) async throws -> T
    ) async throws -> T {
        var configuration = HTTPClient.Configuration()
        do {
            configuration.tlsConfiguration = try await tlsConfigurationProvider()
        } catch {
            throw DownloadFailure(
                reason: "no SVID available for mTLS \(purpose): \(error)", isTransient: false)
        }
        configuration.timeout.connect = timeouts.connect
        configuration.timeout.read = readTimeout ?? timeouts.read
        // AsyncHTTPClient retries connection establishment internally by
        // default. Every caller here already sits inside a retry loop that
        // classifies connection errors as transient and backs off
        // (`ImageCacheService.downloadWithRetry`), so leaving it on nests one
        // backoff schedule inside another — a refused connection takes ~30s to
        // surface before our own first retry even begins. One layer owns
        // retrying, and it is the one that can also re-resolve the URL.
        configuration.connectionPool.retryConnectionEstablishment = false
        // AsyncHTTPClient offers no verification callback for the handshake.
        // These run on every new connection once it is negotiated and before
        // the pool may use it, and a failure discards the connection, so no
        // request reaches a server the verifier refused. Both are set because
        // the server picks the HTTP version.
        configuration.http1_1ConnectionDebugInitializer = verifyServer
        configuration.http2ConnectionDebugInitializer = verifyServer

        // Always NIOSSL: the default group on Apple platforms hands TLS to
        // Network.framework, where the verifier has no certificate to read.
        let client = HTTPClient(
            eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton), configuration: configuration)
        do {
            let result = try await operation(client)
            try await client.shutdown()
            return result
        } catch {
            try? await client.shutdown()
            throw error
        }
    }

    private func streamWithClient(
        _ client: HTTPClient, url: URL, to destinationPath: String, sparse: Bool
    ) async throws {
        let request = HTTPClientRequest(url: url.absoluteString)

        let response: HTTPClientResponse
        do {
            response = try await client.execute(
                request, deadline: .now() + timeouts.request, logger: logger)
        } catch {
            // Connection-level failures (refused, reset, TLS handshake against
            // a restarting Envoy) are transient by nature.
            throw DownloadFailure(reason: "request failed: \(error)", isTransient: true)
        }

        guard response.status == .ok else {
            let transient =
                response.status.code >= 500 || response.status.code == 408 || response.status.code == 429
            throw DownloadFailure(reason: "HTTP \(response.status.code)", isTransient: transient)
        }

        // Written through NIOFileSystem rather than FileHandle: a multi-GB body
        // is thousands of write(2) calls, and issuing them synchronously would
        // block a cooperative-pool thread for the whole transfer — with a few
        // cold image pulls in flight that is enough to starve the executor.
        // The buffered writer also takes a ByteBuffer directly, so there is no
        // per-chunk copy into Data.
        do {
            try await FileSystem.shared.withFileHandle(
                forWritingAt: FilePath(destinationPath),
                options: .newFile(replaceExisting: true)
            ) { handle in
                if sparse {
                    var writer = SparseChunkWriter(handle)
                    for try await buffer in response.body {
                        try await writer.write(buffer)
                    }
                    try await writer.finish()
                    return
                }
                try await handle.withBufferedWriter { writer in
                    for try await buffer in response.body {
                        _ = try await writer.write(contentsOf: buffer)
                    }
                }
            }
        } catch {
            throw DownloadFailure(reason: "body stream failed: \(error)", isTransient: true)
        }
    }
}
