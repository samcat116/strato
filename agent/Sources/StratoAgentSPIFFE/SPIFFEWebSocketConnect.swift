import Foundation
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket
import SPIFFEVerification
import WebSocketKit
import X509

// MARK: - Peer pinning

/// The control plane identity an agent connection must verify: the exact
/// SPIFFE ID the server's leaf certificate has to carry, plus the trust
/// bundle its chain must verify against.
///
/// Chaining to the trust bundle alone is not authentication of the control
/// plane — every workload in the trust domain holds a bundle-signed SVID, so
/// any of them (including another enrolled agent) could otherwise stand up a
/// rogue control plane. See issue #552.
public struct SPIFFEPeerPinning: Sendable {
    /// The exact `spiffe://` URI the peer's leaf certificate must present.
    public let expectedSPIFFEID: String
    /// Parsed trust bundle the presented chain must verify against.
    public let trustRoots: [Certificate]

    /// - Parameters:
    ///   - expectedSPIFFEID: The exact `spiffe://` URI to pin.
    ///   - trustBundlePEM: The trust bundle as PEM certificate strings (the
    ///     form SVIDs carry it in).
    public init(expectedSPIFFEID: String, trustBundlePEM: [String]) throws {
        self.expectedSPIFFEID = expectedSPIFFEID
        self.trustRoots = try trustBundlePEM.map { try Certificate(pemEncoded: $0) }
    }

    /// Pin `expectedSPIFFEID`, verified against the roots `svid` holds for
    /// *that identity's own* trust domain.
    ///
    /// This is what makes the pin work across a federation boundary (issue
    /// #600): with an agent in `org-<id>.strato.local` and a control plane in
    /// the platform domain, the SVID's own bundle cannot verify the peer, but
    /// its federated bundle for the platform domain can. In the single-domain
    /// case the peer's domain *is* the SVID's, so this selects the same
    /// `trustBundle` the bundle-only initializer above uses.
    ///
    /// Throws when the SVID holds no roots for the peer's domain, and when the
    /// pinned ID is not a well-formed SPIFFE URI. Both are refusals to
    /// connect, never a fallback to the local bundle — #552's pin is
    /// fail-closed and stays that way.
    public init(expectedSPIFFEID: String, svid: X509SVID) throws {
        guard let peer = SPIFFEIdentity(uri: expectedSPIFFEID), !peer.trustDomain.isEmpty else {
            throw SPIFFEError.invalidSPIFFEID(expectedSPIFFEID)
        }
        guard let rootsPEM = svid.roots(forTrustDomain: peer.trustDomain) else {
            throw SPIFFEError.noRootsForTrustDomain(
                peerTrustDomain: peer.trustDomain,
                ownTrustDomain: svid.spiffeID.trustDomain,
                federated: Array(svid.federatedBundles.keys)
            )
        }
        try self.init(expectedSPIFFEID: expectedSPIFFEID, trustBundlePEM: rootsPEM)
    }
}

// MARK: - Connector

/// Establishes a `wss://` WebSocket connection that verifies the server is
/// one specific SPIFFE workload.
///
/// websocket-kit's `WebSocket.connect` builds its own channel pipeline from a
/// `TLSConfiguration`, which has no way to carry a custom verification
/// callback — and `.noHostnameVerification` (the only mode compatible with
/// URI-SAN-only SVID certificates) would otherwise leave "chains to the
/// bundle" as the sole check. So this connector builds the pipeline itself:
/// `ClientBootstrap` → `NIOSSLClientHandler` with a pinned-identity
/// verification callback → HTTP upgrade → hand the upgraded channel to
/// websocket-kit's channel-taking entry point.
public enum SPIFFEWebSocketConnector {
    /// Connect to `url` (must be `wss://`), verifying the server against
    /// `pinning`, and invoke `onUpgrade` with the established WebSocket.
    ///
    /// The returned future completes when the HTTP upgrade finishes (after
    /// TLS verification succeeded), or fails if the connection, handshake, or
    /// upgrade fails, or if none of that has finished within `timeout`.
    public static func connect(
        to url: String,
        headers: HTTPHeaders,
        tlsConfiguration: TLSConfiguration,
        pinning: SPIFFEPeerPinning,
        maxFrameSize: Int,
        timeout: TimeAmount = .seconds(15),
        on eventLoopGroup: any EventLoopGroup,
        logger: Logger,
        onUpgrade: @Sendable @escaping (WebSocket) -> Void
    ) -> EventLoopFuture<Void> {
        let eventLoop = eventLoopGroup.any()
        guard let parsed = URL(string: url), parsed.scheme == "wss", let host = parsed.host else {
            return eventLoop.makeFailedFuture(SPIFFEWebSocketError.invalidURL(url))
        }
        let port = parsed.port ?? 443
        let path = parsed.path.isEmpty ? "/" : parsed.path
        let query = parsed.query

        // Built once per connection attempt rather than inside the channel
        // initializer: a bad TLS configuration then fails before the TCP
        // connect instead of after it.
        let sslContext: NIOSSLContext
        do {
            sslContext = try NIOSSLContext(configuration: tlsConfiguration)
        } catch {
            return eventLoop.makeFailedFuture(error)
        }

        // NIOSSL custom verification callbacks replace BoringSSL's
        // verification entirely: the verifier chain-walks against the trust
        // bundle AND requires the pinned SPIFFE ID as a URI SAN on the leaf.
        // Marked @Sendable so the channel initializer (itself a @Sendable
        // closure) can capture it; it closes over only Sendable values
        // (`pinning`, `logger`). A @Sendable closure still satisfies the
        // non-Sendable `NIOSSLCustomVerificationCallbackWithMetadata` parameter.
        let verification:
            @Sendable ([NIOSSLCertificate], EventLoopPromise<NIOSSLVerificationResultWithMetadata>) -> Void = {
                certificates, promise in
                SPIFFEPeerVerifier.verifyPeerChain(
                    certificates,
                    roots: pinning.trustRoots,
                    expectedSPIFFEID: pinning.expectedSPIFFEID,
                    peerDescription: "control plane",
                    logger: logger,
                    promise: promise
                )
            }

        let upgradePromise = eventLoop.makePromise(of: Void.self)
        let bootstrap = ClientBootstrap(group: eventLoopGroup)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .channelInitializer { channel in
                do {
                    let tlsHandler: NIOSSLClientHandler
                    do {
                        tlsHandler = try NIOSSLClientHandler(
                            context: sslContext, serverHostname: host,
                            customVerificationCallbackWithMetadata: verification)
                    } catch let error as NIOSSLExtraError where error == .cannotUseIPAddressInSNI {
                        tlsHandler = try NIOSSLClientHandler(
                            context: sslContext, serverHostname: nil,
                            customVerificationCallbackWithMetadata: verification)
                    }
                    try channel.pipeline.syncOperations.addHandler(tlsHandler)

                    let requestHandler = WebSocketUpgradeRequestHandler(
                        host: host, path: path, query: query, headers: headers,
                        upgradePromise: upgradePromise)
                    let requestHandlerBox = NIOLoopBound(requestHandler, eventLoop: channel.eventLoop)

                    let websocketUpgrader = NIOWebSocketClientUpgrader(
                        maxFrameSize: maxFrameSize,
                        automaticErrorHandling: true,
                        upgradePipelineHandler: { channel, _ in
                            WebSocket.client(on: channel, config: .init(), onUpgrade: onUpgrade)
                        }
                    )
                    let upgradeConfig: NIOHTTPClientUpgradeConfiguration = (
                        upgraders: [websocketUpgrader],
                        completionHandler: { _ in
                            upgradePromise.succeed(())
                            channel.pipeline.syncOperations.removeHandler(
                                requestHandlerBox.value, promise: nil)
                        }
                    )
                    try channel.pipeline.syncOperations.addHTTPClientHandlers(
                        leftOverBytesStrategy: .forwardBytes,
                        withClientUpgrade: upgradeConfig
                    )
                    try channel.pipeline.syncOperations.addHandler(requestHandler)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }

        let deadline = NIODeadline.now() + timeout
        let connect = bootstrap.connectTimeout(timeout).connect(host: host, port: port)
        connect.cascadeFailure(to: upgradePromise)
        return connect.flatMap { channel in
            // A peer that accepts the connection and then stays silent raises
            // no event at all, so only a deadline can end the wait. Without
            // one, connect() never returns and the reconnect loop, which waits
            // for it, never tries again (#1879). It runs on the channel's own
            // loop: once it fired, the upgrade can't complete any more.
            let expiry = channel.eventLoop.scheduleTask(deadline: deadline) {
                upgradePromise.fail(SPIFFEWebSocketError.timedOut)
                channel.close(promise: nil)
            }
            upgradePromise.futureResult.whenComplete { _ in expiry.cancel() }
            return upgradePromise.futureResult
        }
    }
}

public enum SPIFFEWebSocketError: Error, CustomStringConvertible, Sendable {
    case invalidURL(String)
    case invalidResponseStatus(HTTPResponseHead)
    case closedBeforeUpgrade
    case timedOut

    public var description: String {
        switch self {
        case .invalidURL(let url):
            return "invalid wss:// URL: \(url)"
        case .invalidResponseStatus(let head):
            return "WebSocket upgrade refused: \(head.status)"
        case .closedBeforeUpgrade:
            return "connection closed before the WebSocket upgrade completed"
        case .timedOut:
            return "the server accepted the connection but did not complete the WebSocket upgrade in time"
        }
    }
}

// MARK: - Upgrade request handler

/// Sends the HTTP GET upgrade request on channel activation — the
/// `NIOSSLClientHandler` below it buffers the write until the TLS handshake
/// completes — and surfaces a non-upgrade response as an error. Mirrors
/// websocket-kit's internal `HTTPUpgradeRequestHandler`, which is not public.
final class WebSocketUpgradeRequestHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let host: String
    private let path: String
    private let query: String?
    private let headers: HTTPHeaders
    private let upgradePromise: EventLoopPromise<Void>

    private var requestSent = false

    init(host: String, path: String, query: String?, headers: HTTPHeaders, upgradePromise: EventLoopPromise<Void>) {
        self.host = host
        self.path = path
        self.query = query
        self.headers = headers
        self.upgradePromise = upgradePromise
    }

    func channelActive(context: ChannelHandlerContext) {
        self.sendRequest(context: context)
        context.fireChannelActive()
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive {
            self.sendRequest(context: context)
        }
    }

    private func sendRequest(context: ChannelHandlerContext) {
        // This handler can be poked twice, once in handlerAdded and once in
        // channelActive; the request must only go out once.
        if self.requestSent {
            return
        }
        self.requestSent = true

        var headers = self.headers
        headers.add(name: "Host", value: self.host)

        var uri = self.path.hasPrefix("/") ? self.path : "/" + self.path
        if let query = self.query {
            uri += "?\(query)"
        }
        let requestHead = HTTPRequestHead(
            version: HTTPVersion(major: 1, minor: 1),
            method: .GET,
            uri: uri,
            headers: headers
        )
        context.write(self.wrapOutboundOut(.head(requestHead)), promise: nil)

        let emptyBuffer = context.channel.allocator.buffer(capacity: 0)
        context.write(self.wrapOutboundOut(.body(.byteBuffer(emptyBuffer))), promise: nil)
        context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // `NIOHTTPClientUpgradeHandler` consumes the first response in the
        // success case; any response seen here is an upgrade refusal.
        let clientResponse = self.unwrapInboundIn(data)
        switch clientResponse {
        case .head(let responseHead):
            self.upgradePromise.fail(SPIFFEWebSocketError.invalidResponseStatus(responseHead))
        case .body:
            break
        case .end:
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        // A peer that closes cleanly without responding — a TCP FIN with no
        // HTTP response and no error — would otherwise leave the upgrade
        // promise uncompleted and the agent's connect() awaiting forever,
        // which also means its reconnect loop never fires. Failing here is
        // the only thing that turns that into a retryable error.
        self.upgradePromise.fail(SPIFFEWebSocketError.closedBeforeUpgrade)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        self.upgradePromise.fail(error)
        context.close(promise: nil)
    }
}
