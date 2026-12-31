import Foundation
import Logging
import NIOCore
import NIOFileSystem
import NIOHTTP1
import NIOPosix
import NIOSSL
import StratoShared
import Testing

@testable import StratoAgentCore

/// Coverage for the SVID-mTLS artifact downloader (issue #493): body streaming
/// to disk, the transient/permanent failure classification the retry loops in
/// `ImageCacheService` depend on, and the origin test that routes agent-update
/// artifacts to the mTLS path.
///
/// These run against a real loopback HTTP origin rather than a stub. The
/// classification is a property of what AsyncHTTPClient actually does with a
/// response — a hand-rolled fake would only assert that the test agrees with
/// itself. TLS is not exercised (a plain-HTTP origin ignores the client
/// configuration entirely); what matters here is everything downstream of the
/// handshake.
@Suite("MTLS artifact downloader", .serialized)
struct MTLSArtifactDownloaderTests {

    // MARK: - Fixed-response loopback origin

    /// Answers every request with one canned status and body, then closes.
    private final class FixedResponseHandler: ChannelInboundHandler, Sendable {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        private let status: HTTPResponseStatus
        private let body: ByteBuffer

        init(status: HTTPResponseStatus, body: ByteBuffer) {
            self.status = status
            self.body = body
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard case .end = unwrapInboundIn(data) else { return }

            var headers = HTTPHeaders()
            headers.add(name: "Content-Length", value: String(body.readableBytes))
            headers.add(name: "Connection", value: "close")
            let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)

            context.write(wrapOutboundOut(.head(head)), promise: nil)
            context.write(wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
            let channel = context.channel
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                channel.close(promise: nil)
            }
        }
    }

    /// Binds a loopback origin on an ephemeral port, runs `test` against it,
    /// and tears it down. Returns whatever `test` returns.
    private func withOrigin<Result>(
        status: HTTPResponseStatus = .ok,
        body: String = "",
        _ test: (_ port: Int) async throws -> Result
    ) async throws -> Result {
        let payload = ByteBuffer(string: body)
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(FixedResponseHandler(status: status, body: payload))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()

        do {
            let port = try #require(channel.localAddress?.port)
            let result = try await test(port)
            try? await channel.close()
            return result
        } catch {
            try? await channel.close()
            throw error
        }
    }

    private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("artifact-tests")

    /// Production budgets except for the connect ceiling, which is cut to keep
    /// the refused-connection test quick — everything it exercises happens
    /// well inside the first attempt.
    private static let testTimeouts = MTLSArtifactDownloader.Timeouts(
        connect: .milliseconds(500), read: .seconds(10), request: .seconds(30))

    private func makeDownloader(
        tlsConfiguration: @escaping MTLSArtifactDownloader.TLSConfigurationProvider = {
            TLSConfiguration.makeClientConfiguration()
        }
    ) -> MTLSArtifactDownloader {
        MTLSArtifactDownloader(
            tlsConfigurationProvider: tlsConfiguration,
            // The origin here speaks plain HTTP and has no identity to check;
            // the pin is covered where there is a handshake, in
            // `SPIFFEUpdateBridgeTests`.
            verifyServer: { $0.eventLoop.makeSucceededVoidFuture() },
            logger: Logger(label: "test"),
            timeouts: Self.testTimeouts
        )
    }

    /// Names of the downloader's temp files currently on disk, so a test can
    /// assert a failed fetch left nothing behind.
    private func artifactTempFiles() -> Set<String> {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? []
        return Set(contents.filter { $0.hasPrefix("strato-artifact-") })
    }

    // MARK: - Streaming

    @Test(
        "A snapshot artifact's empty regions become holes, and its bytes and size stay",
        arguments: [0, 17])
    func snapshotArtifactIsSparse(excess: Int) async throws {
        let chunk = SparseChunkWriter.chunkBytes
        // Data on both sides of empty regions, with an empty end that only the
        // file's size records. Memory and disk files are whole chunks long.
        let head = "head" + String(repeating: "\0", count: 40 * chunk) + "middle"
        let payload = head + String(repeating: "\0", count: 80 * chunk + excess - head.utf8.count)
        let destination = NSTemporaryDirectory() + "sparse-artifact-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: destination) }
        try await withOrigin(body: payload) { port in
            try await makeDownloader().downloadSnapshotArtifact(
                url: URL(string: "http://127.0.0.1:\(port)/rootfs")!, to: destination)
        }

        #expect(try Data(contentsOf: URL(fileURLWithPath: destination)) == Data(payload.utf8))
        let allocated = try #require(SnapshotFootprint.allocatedBytes(at: destination))
        #if os(macOS)
        // Some temporary volumes materialize holes between writes on close.
        // A trailing hole alone doesn't reproduce it, so match both offsets.
        if allocated > Int64(4 * chunk) {
            let control = destination + ".control"
            defer { try? FileManager.default.removeItem(atPath: control) }
            let block = Data(repeating: 1, count: chunk)
            try block.write(to: URL(fileURLWithPath: control))
            let handle = try #require(FileHandle(forWritingAtPath: control))
            try handle.seek(toOffset: UInt64(40 * chunk))
            try handle.write(contentsOf: block)
            try handle.truncate(atOffset: UInt64(payload.utf8.count))
            try handle.close()
            let physical = try #require(SnapshotFootprint.allocatedBytes(at: control))
            if physical >= payload.utf8.count {
                #expect(allocated <= physical)
                return
            }
        }
        #endif
        #expect(allocated <= Int64(4 * chunk))
    }

    @Test("The sparse writer skips zero chunks even when the filesystem materializes holes")
    func skipsZeroChunks() async throws {
        let chunk = SparseChunkWriter.chunkBytes
        let destination = NSTemporaryDirectory() + "sparse-writes-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: destination) }
        try await FileSystem.shared.withFileHandle(
            forWritingAt: FilePath(destination), options: .newFile(replaceExisting: true)
        ) { handle in
            // A write of zeros would overwrite the markers in the full and
            // trailing partial chunks. A skipped write leaves them intact.
            for offset in [chunk, 3 * chunk] {
                try await handle.write(contentsOf: ByteBuffer(string: "x"), toAbsoluteOffset: Int64(offset))
            }
            var writer = SparseChunkWriter(handle)
            var bytes = ByteBuffer(repeating: 0, count: 3 * chunk + 1)
            bytes.setString("a", at: 0)
            bytes.setString("b", at: 2 * chunk)
            try await writer.write(bytes)
            try await writer.finish()
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: destination))
        try #require(data.count == 3 * chunk + 1)
        #expect([data[0], data[chunk], data[2 * chunk], data[3 * chunk]] == Array("axbx".utf8))
    }

    @Test("A body larger than the writer's buffer round-trips intact")
    func streamsLargeBody() async throws {
        // Comfortably past the 512 KiB buffered-writer capacity, so the write
        // path actually flushes mid-stream rather than landing in one chunk.
        let payload = String(repeating: "strato", count: 200_000)
        let downloaded = try await withOrigin(body: payload) { port in
            try await makeDownloader().fetchToTemporaryFile(
                url: URL(string: "http://127.0.0.1:\(port)/image")!, in: scratch)
        }
        defer { try? FileManager.default.removeItem(at: downloaded) }

        let written = try String(contentsOf: downloaded, encoding: .utf8)
        #expect(written.count == payload.count)
        #expect(written == payload)
    }

    @Test("The update-artifact adapter writes to the destination it is given")
    func downloadArtifactWritesToDestination() async throws {
        let payload = "agent tarball bytes"
        let destination = NSTemporaryDirectory() + "strato-update-test-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: destination) }

        try await withOrigin(body: payload) { port in
            try await makeDownloader().downloadArtifact(
                url: URL(string: "http://127.0.0.1:\(port)/strato-agent.tar.gz")!,
                to: destination)
        }

        #expect(try String(contentsOfFile: destination, encoding: .utf8) == payload)
    }

    @Test("A guest identity mint decodes the bounded STR-57 response")
    func mintsGuestIdentity() async throws {
        let vmId = UUID()
        let expected = GuestJWTSVIDResponse(
            token: "header.payload.signature",
            spiffeId: "spiffe://strato.local/vm/\(vmId.uuidString)",
            audiences: ["spiffe://strato.local/control-plane"],
            expiresAt: Date(timeIntervalSince1970: 2_000_000_300),
            issuedAt: Date(timeIntervalSince1970: 2_000_000_000))
        let body = String(decoding: try WireProtocol.makeEncoder().encode(expected), as: UTF8.self)

        let received = try await withOrigin(body: body) { port in
            try await makeDownloader().mintGuestIdentity(
                controlPlaneBaseURL: "http://127.0.0.1:\(port)",
                vmId: vmId,
                audience: "spiffe://strato.local/control-plane",
                ttlSeconds: 300)
        }

        #expect(received == expected)
    }

    @Test("A guest certificate is decoded, and a refusal keeps its status and reason")
    func issuesGuestCertificate() async throws {
        let expected = GuestCertificateResponse(
            spiffeId: "spiffe://org-1.strato.local/vm/1", placementGeneration: 4, certificateChain: [Data([1])],
            trustBundle: [Data([2])], bundleSequence: 3, expiresAt: Date(timeIntervalSince1970: 2_000_000_300))
        let request = GuestCertificateRequest(placementGeneration: 4, certificateSigningRequest: Data([5]))
        let ask: @Sendable (Int) async throws -> GuestCertificateResponse = { port in
            try await makeDownloader().issueGuestCertificate(
                controlPlaneBaseURL: "http://127.0.0.1:\(port)", collection: "vms", guestID: UUID(),
                request: request)
        }

        let body = String(decoding: try WireProtocol.makeEncoder().encode(expected), as: UTF8.self)
        #expect(try await withOrigin(body: body, ask) == expected)
        await #expect(throws: MTLSArtifactDownloader.GuestCertificateRefusal(status: 409, reason: "moved")) {
            try await withOrigin(status: .conflict, body: #"{"error":true,"reason":"moved"}"#, ask)
        }
        let unreadable = MTLSArtifactDownloader.GuestCertificateRefusal(status: 503, reason: "Service Unavailable")
        await #expect(throws: unreadable) {
            try await withOrigin(status: .serviceUnavailable, body: "upstream", ask)
        }
        // Not a failure to reach the control plane, which is what else is thrown.
        await #expect(throws: MTLSArtifactDownloader.UnreadableGuestCertificate.self) {
            try await withOrigin(body: "<html>", ask)
        }
    }

    // MARK: - Failure classification

    @Test(
        "Server-side and throttling statuses are transient",
        arguments: [HTTPResponseStatus.internalServerError, .serviceUnavailable, .requestTimeout, .tooManyRequests]
    )
    func serverFailuresAreTransient(status: HTTPResponseStatus) async throws {
        let before = artifactTempFiles()

        await #expect(throws: ImageCacheService.TransientDownloadFailure.self) {
            try await withOrigin(status: status) { port in
                try await makeDownloader().fetchToTemporaryFile(
                    url: URL(string: "http://127.0.0.1:\(port)/image")!, in: scratch)
            }
        }

        #expect(artifactTempFiles().subtracting(before).isEmpty, "a failed fetch must not leak its temp file")
    }

    @Test(
        "Client-error statuses are permanent",
        arguments: [HTTPResponseStatus.notFound, .forbidden, .unauthorized]
    )
    func clientFailuresArePermanent(status: HTTPResponseStatus) async throws {
        let before = artifactTempFiles()

        await #expect(throws: ImageCacheError.self) {
            try await withOrigin(status: status) { port in
                try await makeDownloader().fetchToTemporaryFile(
                    url: URL(string: "http://127.0.0.1:\(port)/image")!, in: scratch)
            }
        }

        #expect(artifactTempFiles().subtracting(before).isEmpty, "a failed fetch must not leak its temp file")
    }

    @Test("A refused connection is transient")
    func refusedConnectionIsTransient() async throws {
        // Bind and immediately close, so the port is almost certainly free but
        // was recently valid — the closest reproducible stand-in for an Envoy
        // that is restarting.
        let deadPort = try await withOrigin { port in port }

        await #expect(throws: ImageCacheService.TransientDownloadFailure.self) {
            try await makeDownloader().fetchToTemporaryFile(
                url: URL(string: "http://127.0.0.1:\(deadPort)/image")!, in: scratch)
        }
    }

    @Test("No available SVID is permanent, not transient")
    func missingSVIDIsPermanent() async throws {
        struct NoSVID: Error {}

        // A retry cannot mint a credential mid-operation, so this must end the
        // retry loop rather than spin it.
        await #expect(throws: ImageCacheError.self) {
            try await makeDownloader(tlsConfiguration: { throw NoSVID() })
                .fetchToTemporaryFile(url: URL(string: "https://cp.example/image")!, in: scratch)
        }
    }

    // MARK: - Origin matching (routes agent-update artifacts to mTLS)

    @Test("An implied default port matches an explicit one")
    func targetsOriginAcrossImpliedPorts() {
        // The bug this guards: URL.port is nil for an implied port, so a raw
        // comparison reads these as different origins and the artifact would
        // be fetched with no client certificate.
        #expect(
            MTLSArtifactDownloader.targetsOrigin(
                URL(string: "https://cp.example:443/a.tar.gz")!, of: "https://cp.example"))
        #expect(
            MTLSArtifactDownloader.targetsOrigin(
                URL(string: "https://cp.example/a.tar.gz")!, of: "https://cp.example:443"))
        #expect(
            MTLSArtifactDownloader.targetsOrigin(URL(string: "http://cp.example:80/a.tar.gz")!, of: "http://cp.example")
        )
    }

    @Test("An explicit non-default port must match exactly")
    func targetsOriginWithExplicitPort() {
        #expect(
            MTLSArtifactDownloader.targetsOrigin(
                URL(string: "https://cp.example:8443/a.tar.gz")!, of: "https://cp.example:8443"))
        #expect(
            !MTLSArtifactDownloader.targetsOrigin(
                URL(string: "https://cp.example:8443/a.tar.gz")!, of: "https://cp.example"))
        #expect(
            !MTLSArtifactDownloader.targetsOrigin(
                URL(string: "https://cp.example/a.tar.gz")!, of: "https://cp.example:8443"))
    }

    @Test("A different scheme, host, or no host at all is not the same origin")
    func targetsOriginRejectsOtherOrigins() {
        let base = "https://cp.example:8443"
        // GitHub releases — the common case — must keep the stock downloader.
        #expect(
            !MTLSArtifactDownloader.targetsOrigin(
                URL(string: "https://github.com/o/r/releases/download/v1/a.tar.gz")!, of: base))
        #expect(!MTLSArtifactDownloader.targetsOrigin(URL(string: "http://cp.example:8443/a.tar.gz")!, of: base))
        // A file:// override on an air-gapped host has no origin to match.
        #expect(!MTLSArtifactDownloader.targetsOrigin(URL(string: "file:///opt/strato/a.tar.gz")!, of: base))
        #expect(
            !MTLSArtifactDownloader.targetsOrigin(URL(string: "https://cp.example:8443/a.tar.gz")!, of: "not a url"))
    }
}
