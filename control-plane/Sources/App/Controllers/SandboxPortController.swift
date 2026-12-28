import Foundation
import NIOWebSocket
import StratoShared
import Vapor

/// `GET /api/sandboxes/:id/ports/:port/connect`: a WebSocket that is one
/// connection to a TCP port inside a running sandbox (STR-318). `strato
/// sandbox forward` opens one for every connection it accepts.
///
/// `SandboxPortFrame` describes what is said on it. It needs the permission
/// that exec needs, because whoever can run commands in a sandbox can reach
/// its ports already. An open connection ends when its caller loses that
/// permission.
struct SandboxPortController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let port = routes.grouped("api", "sandboxes", ":sandboxID", "ports", ":port")
        port.get("connect", use: connect)
        port.post("preview", use: openPreview)
        routes.get("api", "sandbox-previews", use: previewSettings)
    }

    /// Checks that the caller may reach the port in the route.
    private func authorizedPort(_ req: Request) async throws -> SandboxPreviewTarget {
        let sandboxID = try req.requireUUIDParameter("sandboxID", reason: "Invalid sandbox ID")
        guard let port = req.parameters.get("port").flatMap(UInt16.init), port > 0 else {
            throw Abort(.badRequest, reason: "The port must be a number from 1 to 65535")
        }
        _ = try await req.authorizedSandbox(sandboxID, action: "sandbox:exec")
        return SandboxPreviewTarget(sandboxID: sandboxID, port: port)
    }

    func connect(req: Request) async throws -> Response {
        // Checked before the upgrade, so that a refusal is an ordinary response.
        let target = try await authorizedPort(req)
        guard req.headers[canonicalForm: "upgrade"].contains(where: { $0.lowercased() == "websocket" }) else {
            throw Abort(.upgradeRequired, reason: "This endpoint only speaks WebSocket")
        }

        let response = Response(status: .switchingProtocols)
        response.upgrader = WebSocketUpgrader(
            maxFrameSize: .init(integerLiteral: SandboxStreamLimits.maxDataBytes),
            shouldUpgrade: { req.eventLoop.makeSucceededFuture([:]) },
            onUpgrade: { websocket in
                let client = WebSocketByteStream(websocket)
                Task { await Self.serve(client, target: target, on: req) }
            })
        return response
    }

    /// How long the sandbox may take to accept what a client sent before it left.
    private static let deliveryTimeAfterClose = Duration.seconds(2)

    private static func serve(_ client: WebSocketByteStream, target: SandboxPreviewTarget, on req: Request) async {
        do {
            let stream = try await req.application.sandboxStreams.open(
                sandboxID: target.sandboxID, target: .port(target.port))
            // A server that takes nothing holds up the relay, which then does
            // not notice that the client left.
            let departure = Task {
                await client.closed()
                try await Task.sleep(for: deliveryTimeAfterClose)
                await stream.close()
            }
            defer { departure.cancel() }
            let stopWatchingAccess = req.watchAccess("sandbox:exec", on: IAMNode(type: .sandbox, id: target.sandboxID))
            {
                await client.fail(SandboxStreamError(.failed, "You no longer have access to this sandbox"))
                await stream.close()
            }
            defer { stopWatchingAccess() }
            do {
                try await client.start()
                try await stream.relay(with: client)
            } catch {
                await stream.close()
                throw error
            }
            await stream.close()
            await client.finish()
        } catch {
            if !(error is SandboxStreamError) {
                req.logger.debug("Connection to a sandbox port ended: \(error)")
            }
            await client.fail(error as? SandboxStreamError ?? SandboxStreamError(.failed))
        }
    }
}

// MARK: - Previews

extension SandboxPortController {
    struct PreviewSettings: Content {
        let enabled: Bool
    }

    struct PreviewRequest: Content {
        /// Where in the preview to go first.
        let path: String?
    }

    struct PreviewResponse: Content {
        let url: String
        let origin: String
        let token: String
        let expiresAt: Date
    }

    func previewSettings(req: Request) async throws -> PreviewSettings {
        PreviewSettings(enabled: req.application.sandboxPreviews != nil)
    }

    /// `POST /api/sandboxes/:id/ports/:port/preview`: what it takes to see the
    /// port in a browser, or to reach it from a program over HTTPS.
    func openPreview(req: Request) async throws -> PreviewResponse {
        let target = try await authorizedPort(req)
        guard let previews = req.application.sandboxPreviews else {
            throw Abort(
                .notImplemented,
                reason: "This Strato has no address for previews (SANDBOX_PREVIEW_ORIGIN); "
                    + "use 'strato sandbox forward' instead")
        }
        let path = req.body.data == nil ? "/" : try req.content.decode(PreviewRequest.self).path ?? "/"
        // It ends up in a Location header, where "//host" and "/\\host" would
        // lead somewhere else.
        guard path.hasPrefix("/"), !path.hasPrefix("//"), path.utf8.count <= 2048,
            path.utf8.allSatisfy({ (0x21...0x7e).contains($0) && $0 != UInt8(ascii: "\\") })
        else {
            throw Abort(.badRequest, reason: "The path must begin with a single / and be percent-encoded")
        }
        _ = try req.requireActingPrincipal()
        guard let signIn = req.signIn else {
            throw Abort(.unauthorized, reason: "This sign-in cannot open previews")
        }
        let pass = SandboxPreviewPass(
            kind: .access, target: target, principalType: signIn.principalType, principalID: signIn.principalID,
            sessionEpoch: signIn.sessionEpoch, source: signIn.source, credentialExpiresAt: req.tokenExpiresAt)
        let (token, expiresAt) = try previews.token(for: pass)
        return PreviewResponse(
            url: try previews.url(opening: pass, path: path), origin: previews.address.origin(of: target),
            token: token, expiresAt: expiresAt)
    }
}

/// The control plane's end of a sandbox port WebSocket.
private struct WebSocketByteStream: ByteDuplex {
    private let websocket: WebSocket
    private let bytes: FlowControlledStream

    private enum Received: Sendable {
        case binary(Data)
        case text(String)
    }

    /// Call on the WebSocket's event loop, before any frame can arrive.
    init(_ websocket: WebSocket) {
        self.websocket = websocket
        let bytes = FlowControlledStream(window: SandboxStreamLimits.window) { frame in
            switch frame {
            case .data(let data, let end):
                if !data.isEmpty { try await websocket.send([UInt8](data)) }
                if end { try await websocket.send(SandboxPortFrame.end.text) }
            case .window(let count):
                try await websocket.send(SandboxPortFrame.window(count).text)
            }
        }
        self.bytes = bytes

        // Keeps a quiet connection open through proxies, and notices a client
        // that has gone away.
        websocket.pingInterval = .seconds(30)

        // One consumer keeps the frames in order. It never waits for long, so
        // what a client may have queued here is bounded by its window.
        let (received, queue) = AsyncStream.makeStream(of: Received.self)
        websocket.onBinary { _, buffer in queue.yield(.binary(Data(buffer.readableBytesView))) }
        websocket.onText { _, text in queue.yield(.text(text)) }
        websocket.onClose.whenComplete { _ in queue.finish() }
        Task {
            do {
                for await frame in received {
                    switch frame {
                    case .binary(let data): try await bytes.receive(data)
                    case .text(let text):
                        switch try SandboxPortFrame(text: text) {
                        case .window(let count): try await bytes.receiveCredit(count)
                        case .end: try await bytes.receive(Data(), end: true)
                        case .connected, .error: break
                        }
                    }
                }
                await bytes.close(error: SandboxStreamError(.cancelled))
            } catch {
                await bytes.close(error: error)
            }
        }
    }

    /// Returns once the client is gone.
    func closed() async { try? await websocket.onClose.get() }

    /// Tells the client that the port has answered and lets it send.
    func start() async throws {
        try await websocket.send(SandboxPortFrame.connected.text)
        try await websocket.send(SandboxPortFrame.window(SandboxStreamLimits.window).text)
    }

    func read() async throws -> Data? { try await bytes.read() }
    func write(_ data: Data) async throws { try await bytes.write(data) }
    func endWriting() async throws { try await bytes.endWriting() }

    func finish() async {
        await bytes.close()
        websocket.closeAbandoningStalledPeer(code: .normalClosure)
    }

    func fail(_ error: SandboxStreamError) async {
        await bytes.close(error: error)
        guard !websocket.isClosed else { return }
        let frame = SandboxPortFrame.error(
            SandboxPortFailure(error.reason), message: error.errorDescription ?? "The connection failed")
        if let text = try? frame.text { websocket.send(text, promise: nil) }
        websocket.closeAbandoningStalledPeer(code: .normalClosure)
    }
}
