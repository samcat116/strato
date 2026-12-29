import Vapor

extension Request {
    /// Answers with an upgrade to WebSocket.
    ///
    /// A route handler calls this once it has authorized the request, so that a
    /// refusal is an ordinary response with a status. `RoutesBuilder.webSocket`
    /// runs its handler only after the upgrade, too late for that.
    func upgradeToWebSocket(
        maxFrameSize: WebSocketMaxFrameSize = .default,
        onUpgrade: @Sendable @escaping (WebSocket) -> Void
    ) throws -> Response {
        guard headers[canonicalForm: "upgrade"].contains(where: { $0.lowercased() == "websocket" }) else {
            throw Abort(.upgradeRequired, reason: "This endpoint only speaks WebSocket")
        }
        return webSocket(maxFrameSize: maxFrameSize) { request, socket in
            guard request.application.openWebSockets.add(socket) else { return }
            onUpgrade(socket)
        }
    }
}
