import Crypto
import Foundation
import Synchronization
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket
import Testing
import WebSocketKit
import X509

@testable import StratoAgentSPIFFE
import StratoAgentSPIFFETestSupport

/// Tests for the agent's pinned-identity control-plane connection (issue
/// #552): the TLS server must present not just a bundle-signed certificate
/// but the exact pinned control-plane SPIFFE ID. A rogue workload holding a
/// perfectly valid SVID from the same trust domain — the certificate that a
/// chain-only check would accept — must be refused.
@Suite("SPIFFE WebSocket pinning")
struct SPIFFEWebSocketPinningTests {

    private static let logger = Logger(label: "test.spiffe-ws-pinning")
    private static let controlPlaneID = "spiffe://strato.local/control-plane"

    // MARK: - Pinning material

    @Test("SPIFFEPeerPinning parses PEM trust bundles")
    func pinningParsesTrustBundle() throws {
        let pki = try PinningTestPKI()
        let pinning = try SPIFFEPeerPinning(
            expectedSPIFFEID: Self.controlPlaneID, trustBundlePEM: [pki.caPEM])
        #expect(pinning.expectedSPIFFEID == Self.controlPlaneID)
        #expect(pinning.trustRoots.count == 1)

        #expect(throws: (any Error).self) {
            _ = try SPIFFEPeerPinning(
                expectedSPIFFEID: Self.controlPlaneID, trustBundlePEM: ["not a certificate"])
        }
    }

    // MARK: - Connection-level verification

    @Test("Connects and echoes when the server presents the pinned SPIFFE ID", .timeLimit(.minutes(1)))
    func connectsToPinnedControlPlane() async throws {
        let pki = try PinningTestPKI()
        try await withTLSWebSocketServer(serverSVID: pki.controlPlaneSVID) { port in
            let echoed = try await connectAndEcho(port: port, pki: pki)
            #expect(echoed == "echo:ping")
        }
    }

    @Test(
        "Refuses a bundle-signed workload SVID that is not the control plane",
        .timeLimit(.minutes(1)))
    func refusesRogueTrustDomainWorkload() async throws {
        // The attack from issue #552: the server's certificate chains to the
        // trust bundle (it is a real SVID from the same SPIRE deployment) but
        // belongs to another workload. Chain verification alone accepts it;
        // only the pinned-identity check refuses.
        let pki = try PinningTestPKI()
        try await withTLSWebSocketServer(serverSVID: pki.rogueSVID) { port in
            await #expect(throws: (any Error).self) {
                _ = try await connectAndEcho(port: port, pki: pki)
            }
        }
    }

    @Test(
        "Refuses a certificate with the pinned ID that does not chain to the bundle",
        .timeLimit(.minutes(1)))
    func refusesForeignCertificateWithPinnedID() async throws {
        // The converse attack: right SPIFFE ID, wrong issuer. The URI SAN
        // matches but the chain walk against the trust bundle must fail.
        let pki = try PinningTestPKI()
        try await withTLSWebSocketServer(serverSVID: pki.foreignControlPlaneSVID) { port in
            await #expect(throws: (any Error).self) {
                _ = try await connectAndEcho(port: port, pki: pki)
            }
        }
    }

    @Test("Rejects a non-wss URL", .timeLimit(.minutes(1)))
    func rejectsNonWSSURL() async throws {
        let pki = try PinningTestPKI()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        let tlsConfiguration = try SPIFFETLSConfig.makeClientConfiguration(svid: pki.agentSVID)
        let pinning = try SPIFFEPeerPinning(
            expectedSPIFFEID: Self.controlPlaneID, trustBundlePEM: [pki.caPEM])

        await #expect(throws: (any Error).self) {
            try await SPIFFEWebSocketConnector.connect(
                to: "ws://127.0.0.1:1/agent/ws",
                headers: HTTPHeaders(),
                tlsConfiguration: tlsConfiguration,
                pinning: pinning,
                maxFrameSize: 1 << 24,
                on: group,
                logger: Self.logger,
                onUpgrade: { _ in }
            ).get()
        }
        try? await group.shutdownGracefully()
    }

    @Test(
        "Fails rather than hangs when the server closes before upgrading",
        .timeLimit(.minutes(1)))
    func failsWhenServerClosesBeforeUpgrade() async throws {
        // A peer that completes the TLS handshake and then closes cleanly
        // sends no HTTP response and raises no error, so nothing but
        // channelInactive can complete the upgrade promise. Without that the
        // agent's connect() awaits forever and its reconnect loop never runs.
        let pki = try PinningTestPKI()
        try await withClosingTLSServer(serverSVID: pki.controlPlaneSVID) { port in
            await #expect(throws: (any Error).self) {
                _ = try await connectAndEcho(port: port, pki: pki)
            }
        }
    }

    @Test(
        "Fails rather than hangs when the server never answers",
        .timeLimit(.minutes(1)), arguments: [false, true])
    func failsWhenServerStaysSilent(completesHandshake: Bool) async throws {
        // A peer or middlebox that accepts the connection and then says
        // nothing, either at once or after the TLS handshake.
        let pki = try PinningTestPKI()
        let closed = Mutex(false)
        try await withServer(handlers: {
            let silent = SilentHandler { closed.withLock { $0 = true } }
            guard completesHandshake else { return [silent] }
            let context = try NIOSSLContext(configuration: Self.serverTLSConfiguration(svid: pki.controlPlaneSVID))
            return [NIOSSLServerHandler(context: context), silent]
        }) { port in
            let error = await #expect(throws: SPIFFEWebSocketError.self) {
                _ = try await connectAndEcho(port: port, pki: pki, timeout: .milliseconds(500))
            }
            guard case .timedOut = error else {
                Issue.record("expected a timeout, got \(String(describing: error))")
                return
            }
            // The abandoned connection must not stay open on the server.
            while !closed.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        }
    }

    // MARK: - Client plumbing

    /// Connect to the in-process server with the agent's SVID and pinned
    /// control-plane ID, send one text frame, and return the reply.
    private func connectAndEcho(
        port: Int, pki: PinningTestPKI, timeout: TimeAmount = .seconds(15)
    ) async throws -> String {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        // The real client path: mTLS material from the agent SVID via
        // SPIFFETLSConfig, identity pinning from the trust bundle.
        let tlsConfiguration = try SPIFFETLSConfig.makeClientConfiguration(svid: pki.agentSVID)
        let pinning = try SPIFFEPeerPinning(
            expectedSPIFFEID: Self.controlPlaneID, trustBundlePEM: [pki.caPEM])

        do {
            let echoed: String = try await withCheckedThrowingContinuation { continuation in
                let resumed = ResumeGuard()
                let future = SPIFFEWebSocketConnector.connect(
                    to: "wss://127.0.0.1:\(port)/agent/ws?name=test-agent",
                    headers: HTTPHeaders(),
                    tlsConfiguration: tlsConfiguration,
                    pinning: pinning,
                    maxFrameSize: 1 << 24,
                    timeout: timeout,
                    on: group,
                    logger: Self.logger
                ) { ws in
                    ws.onText { ws, text in
                        if resumed.claim() {
                            continuation.resume(returning: text)
                        }
                        _ = ws.close()
                    }
                    ws.send("ping")
                }
                future.whenFailure { error in
                    if resumed.claim() {
                        continuation.resume(throwing: error)
                    }
                }
            }
            try? await group.shutdownGracefully()
            return echoed
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    /// Single-use latch so the continuation resumes exactly once whichever of
    /// success/failure fires first.
    private final class ResumeGuard: Sendable {
        private let resumed = Mutex(false)

        func claim() -> Bool {
            resumed.withLock { resumed in
                guard !resumed else { return false }
                resumed = true
                return true
            }
        }
    }

    // MARK: - In-process TLS WebSocket server

    /// Run `body` with the loopback port of a TLS server that completes the
    /// handshake and then closes cleanly without answering the HTTP upgrade —
    /// a FIN with no response and no error.
    private func withClosingTLSServer(
        serverSVID: X509SVID,
        _ body: (Int) async throws -> Void
    ) async throws {
        let sslContext = try NIOSSLContext(configuration: Self.serverTLSConfiguration(svid: serverSVID))
        try await withServer(
            handlers: { [NIOSSLServerHandler(context: sslContext), CloseOnFirstReadHandler()] }, body)
    }

    /// Run `body` with the loopback port of a server whose connections get
    /// `handlers`.
    private func withServer(
        handlers: @escaping @Sendable () throws -> [any ChannelHandler],
        _ body: (Int) async throws -> Void
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let serverChannel = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                do {
                    try channel.pipeline.syncOperations.addHandlers(handlers())
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()

        do {
            let port = try #require(serverChannel.localAddress?.port)
            try await body(port)
        } catch {
            try? await serverChannel.close()
            try? await group.shutdownGracefully()
            throw error
        }
        try? await serverChannel.close()
        try? await group.shutdownGracefully()
    }

    /// Server-side mTLS material, built directly because
    /// `.fullVerification` hostname-matches the *client* certificate, which an
    /// SVID (URI SAN only) can never satisfy. The real deployment's server
    /// side is Envoy with SPIFFE SAN matchers; here it's enough to require a
    /// client certificate that chains to the trust bundle.
    private static func serverTLSConfiguration(svid: X509SVID) throws -> TLSConfiguration {
        var serverTLS = TLSConfiguration.makeServerConfiguration(
            certificateChain: try svid.certificateChain.map {
                .certificate(try NIOSSLCertificate(bytes: [UInt8]($0.utf8), format: .pem))
            },
            privateKey: .privateKey(try NIOSSLPrivateKey(bytes: [UInt8](svid.privateKey.utf8), format: .pem))
        )
        serverTLS.trustRoots = .certificates(
            try svid.trustBundle.map { try NIOSSLCertificate(bytes: [UInt8]($0.utf8), format: .pem) })
        serverTLS.certificateVerification = .noHostnameVerification
        return serverTLS
    }

    /// Run `body` with the loopback port of a TLS WebSocket echo server
    /// presenting `serverSVID` and requiring a client certificate chained to
    /// that SVID's trust bundle — the shape of the control plane's Envoy
    /// front end.
    private func withTLSWebSocketServer(
        serverSVID: X509SVID,
        _ body: (Int) async throws -> Void
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let sslContext = try NIOSSLContext(configuration: Self.serverTLSConfiguration(svid: serverSVID))

        let upgrader = NIOWebSocketServerUpgrader(
            maxFrameSize: 1 << 24,
            automaticErrorHandling: true,
            shouldUpgrade: { channel, _ in
                channel.eventLoop.makeSucceededFuture(HTTPHeaders())
            },
            upgradePipelineHandler: { channel, _ in
                WebSocket.server(on: channel) { ws in
                    ws.onText { ws, text in
                        ws.send("echo:\(text)")
                    }
                }
            }
        )

        let serverChannel = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                do {
                    try channel.pipeline.syncOperations.addHandler(
                        NIOSSLServerHandler(context: sslContext))
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                        withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in })
                    )
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()

        do {
            let port = try #require(serverChannel.localAddress?.port)
            try await body(port)
        } catch {
            try? await serverChannel.close()
            try? await group.shutdownGracefully()
            throw error
        }
        try? await serverChannel.close()
        try? await group.shutdownGracefully()
    }
}

/// Reads everything and answers nothing.
private final class SilentHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let onClose: @Sendable () -> Void

    init(onClose: @escaping @Sendable () -> Void) { self.onClose = onClose }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {}
    func channelInactive(context: ChannelHandlerContext) { onClose() }
}

/// Closes the connection as soon as the client's first plaintext bytes arrive
/// (the HTTP upgrade request), producing a clean close_notify + FIN with no
/// HTTP response and no error.
private final class CloseOnFirstReadHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.close(promise: nil)
    }
}
