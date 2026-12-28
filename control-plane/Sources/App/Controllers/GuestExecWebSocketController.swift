import Fluent
import Foundation
import StratoShared
import Vapor

/// Shared HTTP contract for minting a VM or sandbox exec session.
struct GuestExecRequest: Content {
    let command: [String]
    let env: [String: String]?
    let workingDir: String?
    let tty: Bool?
    let rows: Int?
    let cols: Int?
    let outputMode: GuestExecOutputMode?

    func validate() throws {
        try Validate.guestCommand(command: command, env: env, workingDir: workingDir)
        try Validate.guestTerminalSize(rows: rows, cols: cols)
        try Validate.guestExecFrame(
            command: command, env: env, workingDir: workingDir, tty: tty ?? false, rows: rows, cols: cols)
    }
}

/// Run a command to its end in one request (STR-315).
struct GuestExecRunRequest: Content {
    static let timeoutRange = 1...600
    static let defaultTimeoutSeconds = 60
    /// Combined stdout and stderr bytes.
    static let maxOutputBytes = 1024 * 1024

    let command: [String]
    let env: [String: String]?
    let workingDir: String?
    let timeoutSeconds: Int?
    let maxOutputBytes: Int?

    /// The same command as an exec session without a terminal.
    var session: GuestExecRequest {
        GuestExecRequest(
            command: command, env: env, workingDir: workingDir, tty: false, rows: nil, cols: nil,
            outputMode: .multiplexed)
    }

    /// Checks what a run adds. `session` is checked like any other exec session.
    func validate() throws {
        if let timeoutSeconds, !Self.timeoutRange.contains(timeoutSeconds) {
            throw Abort(
                .badRequest,
                reason:
                    "timeoutSeconds must be between \(Self.timeoutRange.lowerBound) and \(Self.timeoutRange.upperBound)"
            )
        }
        if let maxOutputBytes, !(1...Self.maxOutputBytes).contains(maxOutputBytes) {
            throw Abort(.badRequest, reason: "maxOutputBytes must be between 1 and \(Self.maxOutputBytes)")
        }
    }
}

struct GuestExecRunResponse: Content {
    /// Names this run in logs and audit records.
    let sessionId: String
    let stdout: String
    let stderr: String
    /// Missing when the command was stopped at its timeout.
    let exitCode: Int?
    let truncated: Bool
    let timedOut: Bool
}

/// Browser-facing output framing. Raw mode is the original terminal contract;
/// multiplexed mode keeps stdout and stderr distinct for script-oriented CLI
/// callers without changing the agent wire protocol.
enum GuestExecOutputMode: String, Content, Sendable {
    case raw
    case multiplexed
}

/// Shared response contract consumed by the reusable browser terminal flow.
struct GuestExecSessionResponse: Content {
    let sessionId: String
    let websocketPath: String
    let expiresAt: Date
    /// Echoed so a client never silently assumes multiplexing against an older
    /// control plane that ignored the request field.
    let outputMode: GuestExecOutputMode?
}

/// WebSocket endpoints attaching a browser to a VM or sandbox exec session,
/// modeled on `ConsoleWebSocketController`.
///
/// Flow: `POST /api/{vms|sandboxes}/:id/exec` mints a pending session; the
/// browser then connects to that resource's exec attach route. This handler
/// re-authorizes (`vm:exec` or `sandbox:exec`), consumes the pending
/// session, sends the `GuestExecStartMessage` to the agent, and relays
/// frames until the exec ends, the browser disconnects, or the user loses the
/// permission.
///
/// Browser frame contract:
/// - browser → CP: binary frames are stdin bytes; text frames are JSON
///   control messages (`{"type":"resize","cols":C,"rows":R}` or
///   `{"type":"stdin_eof"}`); unknown text frames are ignored.
/// - CP → browser: `{"type":"ready"}` once the process spawned; binary frames
///   are raw output bytes or a stream tag (0x01 stdout, 0x02 stderr) followed
///   by output bytes when the session selected multiplexed mode;
///   `{"type":"exit","exitCode":N}` then a normal close when it exits;
///   `{"type":"error","message":"..."}` then a close on abnormal end.
struct GuestExecWebSocketController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let sandboxRoutes = routes.grouped("api", "sandboxes")
        sandboxRoutes.webSocket(
            ":sandboxID", "exec", ":sessionID", "attach",
            onUpgrade: { req, ws in
                websocketHandler(req: req, ws: ws, resource: .sandbox)
            })

        let vmRoutes = routes.grouped("api", "vms")
        vmRoutes.webSocket(
            ":vmID", "exec", ":sessionID", "attach",
            onUpgrade: { req, ws in
                websocketHandler(req: req, ws: ws, resource: .virtualMachine)
            })
    }

    private enum Resource: Sendable {
        case sandbox
        case virtualMachine

        var kind: GuestResourceKind {
            switch self {
            case .sandbox: .sandbox
            case .virtualMachine: .virtualMachine
            }
        }

        var parameterName: String {
            switch self {
            case .sandbox: "sandboxID"
            case .virtualMachine: "vmID"
            }
        }

        var iamAction: String {
            switch self {
            case .sandbox: "sandbox:exec"
            case .virtualMachine: "vm:exec"
            }
        }

        var nodeType: IAMNodeType {
            switch self {
            case .sandbox: .sandbox
            case .virtualMachine: .virtualMachine
            }
        }

        var displayName: String {
            switch self {
            case .sandbox: "sandbox"
            case .virtualMachine: "VM"
            }
        }

        var logName: String {
            switch self {
            case .sandbox: "Sandbox"
            case .virtualMachine: "VM"
            }
        }
    }

    // Non-async handler - runs on WebSocket's event loop
    private func websocketHandler(req: Request, ws: WebSocket, resource: Resource) {
        guard let resourceIdString = req.parameters.get(resource.parameterName),
            let resourceId = UUID(uuidString: resourceIdString),
            let sessionId = req.parameters.get("sessionID"),
            !sessionId.isEmpty
        else {
            Task {
                await req.recordAPIRequestAudit(
                    status: .badRequest,
                    force: true,
                    failOpen: true,
                    redactErrorDetails: true)
                try? await ws.send(
                    #"{"type":"error","message":"Invalid \#(resource.displayName) or session ID"}"#)
                try? await ws.close(code: .unacceptableData)
            }
            return
        }

        Task {
            // Authenticate + authorize before touching the session, mirroring
            // the console's validate-before-load ordering.
            guard
                let userId = await validateExecAccess(
                    req: req, ws: ws, resource: resource, resourceId: resourceId)
            else {
                return
            }

            let manager = req.guestExecSessionManager

            // Consume the pending session: it must exist, be unexpired, target
            // this resource, and have been minted for this user.
            let session: GuestExecSessionManager.PendingExecSession
            var claimed: UUID?
            var reservedLease: InteractiveSessionLease?
            do {
                // Another replica may have minted the session.
                await manager.adoptPendingSession(sessionId: sessionId)
                try manager.validatePendingSession(
                    sessionId: sessionId, resourceKind: resource.kind, resourceId: resourceId.uuidString,
                    userId: userId)
                // Reserve the replica slot before consuming the sandbox's
                // one-shot activity lease, so a capacity refusal leaves both
                // the pending session and the lease for a retry (STR-330).
                let reserved = try manager.reserveExecCapacity()
                reservedLease = reserved
                // PostgreSQL decides who gets the single attach, also between
                // replicas. Nothing of this session is touched before that, so
                // a second client can't disturb the first one's.
                guard let id = UUID(uuidString: sessionId) else {
                    throw Abort(.conflict, reason: "Command admission is unavailable")
                }
                switch resource {
                case .sandbox:
                    try await SandboxActivityService.activate(id: resourceId, sessionID: id, on: req.db)
                case .virtualMachine:
                    try await VMExecSessionLimits.attach(id: id, on: req.db)
                }
                claimed = id
                session = try manager.attachSession(
                    sessionId: sessionId,
                    resourceKind: resource.kind,
                    resourceId: resourceId.uuidString,
                    userId: userId,
                    websocket: ws,
                    request: req,
                    reservedLease: reserved
                )
                // The session owns the slot now; it releases it on teardown.
                reservedLease = nil
                await manager.unsharePendingSession(session)
            } catch {
                reservedLease?.release()
                // No start could be dispatched before attach succeeded. This
                // process can release its own rejected claim; crash/reconnect
                // without such proof retains unknown activity instead.
                if let claimed {
                    switch resource {
                    case .sandbox:
                        try? await SandboxActivityService.end(id: resourceId, sessionID: claimed, on: req.db)
                    case .virtualMachine:
                        try? await VMExecSessionLimits.remove(id: claimed, on: req.db)
                    }
                }
                let rejectionStatus = Self.attachRejectionStatus(for: error)
                req.logger.warning(
                    "\(resource.logName) exec attach rejected: \(error)",
                    metadata: [
                        "resourceKind": .string(resource.kind.protocolValue),
                        LogMetadata.guestResourceIDKey(for: resource.kind): .string(
                            resourceId.uuidString),
                        "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                    ])
                await req.recordAPIRequestAudit(
                    status: rejectionStatus,
                    force: true,
                    failOpen: true,
                    redactErrorDetails: true)
                if case GuestExecSessionError.capacityExceeded = error {
                    let frame = TerminationControlFrame(type: "error", message: error.localizedDescription)
                    if let data = try? JSONEncoder().encode(frame), let text = String(data: data, encoding: .utf8) {
                        try? await ws.send(text)
                    }
                    try? await ws.close(code: .unknown(1013))
                    return
                }
                try? await ws.send(#"{"type":"error","message":"Invalid, expired, or already attached exec session"}"#)
                try? await ws.close(code: .policyViolation)
                return
            }

            // The HTTP middleware sees only a successful WebSocket upgrade,
            // before this asynchronous handler validates authorization and
            // consumes the session. Record the generic success only now that
            // both checks have completed; rejection paths above record their
            // final status instead.
            if case .virtualMachine = resource {
                await req.recordAPIRequestAudit(
                    status: .switchingProtocols,
                    failOpen: true,
                    redactErrorDetails: true)
            }

            req.logger.info(
                "\(resource.logName) exec WebSocket connection established",
                metadata: [
                    "resourceKind": .string(resource.kind.protocolValue),
                    LogMetadata.guestResourceIDKey(for: resource.kind): .string(
                        resourceId.uuidString),
                    "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                    "strato.agent.identity": .string(session.agentKey),
                ])

            // Everything sent to the agent for this session flows through a
            // single serial pump: the frame handlers yield synchronously
            // (preserving WebSocket arrival order) and one task relays events
            // to the agent one at a time. Spawning a Task per frame would let
            // the scheduler transpose rapid stdin frames (fast typing, paste),
            // corrupting what runs in the guest. The exec start and the
            // browser-disconnect close ride the same pump — enqueued first and
            // last respectively — so a browser that disconnects while attach
            // setup is still in flight cannot make the close overtake the
            // start on the agent socket and orphan the exec process. Errors
            // are still handled per event. What the client sends waits in
            // `input`, which is bounded; the pump only hears that there is some.
            let (events, eventContinuation) = AsyncStream.makeStream(of: SessionEvent.self)
            let input = ExecInputQueue(admission: req.application.interactiveSessionAdmission)
            Task {
                // Whether the start message reached the agent: a close only
                // needs sending for a session the agent may have spawned.
                var started = false
                for await event in events {
                    switch event {
                    case .start:
                        do {
                            try await manager.sendExecStart(for: session)
                            started = true
                        } catch {
                            req.logger.error("Failed to start guest exec on agent: \(error)")
                            await manager.startFailed(sessionId: sessionId, error)
                            try? await ws.send(
                                #"{"type":"error","message":"Failed to start exec session on agent"}"#)
                            try? await ws.close(code: .unexpectedServerError)
                        }
                    case .input:
                        while let item = input.next() {
                            do {
                                switch item {
                                case .data(let data):
                                    try await manager.routeInput(sessionId: sessionId, data: data)
                                case .resize(let rows, let cols):
                                    try await manager.routeResize(sessionId: sessionId, rows: rows, cols: cols)
                                case .eof:
                                    try await manager.routeInput(sessionId: sessionId, data: nil, eof: true)
                                }
                            } catch {
                                req.logger.error("Failed to route exec input to agent: \(error)")
                                // Later input would arrive with a hole before it.
                                input.close()
                                manager.requestTermination(
                                    sessionId: sessionId, reason: "The connection to the agent was lost")
                            }
                        }
                    case .terminate(let reason):
                        if started {
                            try? await manager.sendExecClose(sessionId: sessionId, reason: reason)
                        }
                        await manager.endSession(sessionId: sessionId, outcome: .terminated, reason: reason)
                        let frame = TerminationControlFrame(type: "error", message: reason)
                        if let data = try? JSONEncoder().encode(frame), let text = String(data: data, encoding: .utf8) {
                            try? await ws.send(text)
                        }
                        try? await ws.close(code: .policyViolation)
                    case .browserClosed:
                        // Tell the agent to tear the exec down before removing
                        // the session. A no-op if the agent already reported
                        // exit/closed (the session is gone by then); skipped
                        // entirely when the start never reached the agent.
                        if started {
                            try? await manager.sendExecClose(sessionId: sessionId, reason: "browser disconnected")
                        }
                        await manager.endSession(
                            sessionId: sessionId,
                            outcome: .terminated,
                            reason: "browser disconnected")
                    }
                }
                input.close()
            }

            // The start is the pump's first event — enqueued before the frame
            // handlers exist, so no input/resize/close can precede it.
            eventContinuation.yield(.start)
            manager.setTerminationHandler(sessionId: sessionId) { reason in
                input.close()
                eventContinuation.yield(.terminate(reason))
            }

            let stopWatchingAccess = req.watchAccess(
                resource.iamAction, on: IAMNode(type: resource.nodeType, id: resourceId)
            ) {
                manager.requestTermination(
                    sessionId: sessionId, reason: "You no longer have access to this \(resource.displayName)")
            }

            let received: @Sendable (ExecInputQueue.Admission) -> Void = { admission in
                manager.noteActivity(sessionId: sessionId)
                switch admission {
                case .wake: eventContinuation.yield(.input)
                case .queued: break
                case .overflow:
                    manager.requestTermination(
                        sessionId: sessionId, reason: "Session closed: input arrived faster than the agent takes it")
                }
            }

            // WebSocketKit's frame-callback setters are loop-bound
            // (`NIOLoopBoundBox`): calling them from this task — which runs on
            // the concurrent executor, not the socket's event loop — trips
            // `EventLoop.preconditionInEventLoop` and kills the whole process.
            // Register them via an explicit hop to the socket's event loop.
            ws.eventLoop.execute {
                // Binary frames are stdin bytes for the exec process.
                ws.onBinary { _, buffer in
                    received(input.append(Data(buffer.readableBytesView)))
                }

                // Text frames are JSON control messages. Unknown or malformed
                // frames are ignored for forward compatibility.
                ws.onText { _, text in
                    switch Self.decodeClientControlFrame(text) {
                    case .resize(let rows, let cols):
                        received(input.resize(rows: rows, cols: cols))
                    case .stdinEOF:
                        received(input.appendEOF())
                    case nil:
                        break
                    }
                }
            }

            ws.onClose.whenComplete { result in
                stopWatchingAccess()
                switch result {
                case .success:
                    req.logger.info(
                        "\(resource.logName) exec WebSocket connection closed",
                        metadata: [
                            "resourceKind": .string(resource.kind.protocolValue),
                            LogMetadata.guestResourceIDKey(for: resource.kind): .string(
                                resourceId.uuidString),
                            "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                        ])
                case .failure(let error):
                    req.logger.error(
                        "\(resource.logName) exec WebSocket connection closed with error: \(error)",
                        metadata: [
                            "resourceKind": .string(resource.kind.protocolValue),
                            LogMetadata.guestResourceIDKey(for: resource.kind): .string(
                                resourceId.uuidString),
                            "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                        ])
                }

                // The teardown is the pump's last event: everything already
                // queued (including the start) reaches the agent first.
                eventContinuation.yield(.browserClosed)
                eventContinuation.finish()
            }
        }
    }

    /// One event on the per-connection serial pump: the initial exec start,
    /// browser frames, and the browser-disconnect teardown, in strict order.
    private enum SessionEvent: Sendable {
        case start
        /// `ExecInputQueue` has something to send.
        case input
        case browserClosed
        case terminate(String)
    }

    private struct TerminationControlFrame: Encodable {
        let type: String
        let message: String
    }

    private struct ClientControlFrame: Decodable {
        let type: String
        let cols: Int?
        let rows: Int?
    }

    enum ClientControl: Equatable, Sendable {
        case resize(rows: Int, cols: Int)
        case stdinEOF
    }

    static func decodeClientControlFrame(_ text: String) -> ClientControl? {
        guard let data = text.data(using: .utf8),
            let frame = try? JSONDecoder().decode(ClientControlFrame.self, from: data)
        else {
            return nil
        }
        switch frame.type {
        case "resize":
            // A size the guest cannot decode is dropped like any malformed
            // frame instead of being forwarded for the guest to refuse
            // (STR-381).
            guard let rows = frame.rows, let cols = frame.cols,
                GuestExecFrame.terminalDimensions.contains(rows), GuestExecFrame.terminalDimensions.contains(cols)
            else { return nil }
            return .resize(rows: rows, cols: cols)
        case "stdin_eof":
            return .stdinEOF
        default:
            return nil
        }
    }

    private static func attachRejectionStatus(for error: any Error) -> HTTPResponseStatus {
        switch error as? GuestExecSessionError {
        case .sessionNotFound:
            return .notFound
        case .sessionExpired:
            return .gone
        case .sessionMismatch:
            return .forbidden
        case .alreadyAttached:
            return .conflict
        case .agentNotConnected:
            return .internalServerError
        case .capacityExceeded:
            return .serviceUnavailable
        case nil:
            return (error as? any AbortError)?.status ?? .internalServerError
        }
    }

    /// Authenticates the request and re-checks the resource's exec permission.
    /// Returns the user ID on success; on any failure it
    /// reports the error over the socket, closes it, and returns nil.
    /// Mirrors `ConsoleWebSocketController.validateConsoleAccess`: authorize
    /// before loading the resource.
    private func validateExecAccess(
        req: Request,
        ws: WebSocket,
        resource: Resource,
        resourceId: UUID
    ) async -> String? {
        do {
            guard let user = req.auth.get(User.self) else {
                req.logger.warning("Guest exec WebSocket authentication failed - no user found")
                await req.recordAPIRequestAudit(
                    status: .unauthorized,
                    force: true,
                    failOpen: true,
                    redactErrorDetails: true)
                try? await ws.send(#"{"type":"error","message":"Authentication required"}"#)
                try? await ws.close(code: .policyViolation)
                return nil
            }

            guard let userId = user.id?.uuidString, !userId.isEmpty else {
                await req.recordAPIRequestAudit(
                    status: .unauthorized,
                    force: true,
                    failOpen: true,
                    redactErrorDetails: true)
                try? await ws.send(#"{"type":"error","message":"Invalid user session"}"#)
                try? await ws.close(code: .policyViolation)
                return nil
            }

            // Authorize before touching the pending session, so a session id
            // cannot outlive a revoked permission and become a standing grant.
            let hasPermission = try await req.can(
                resource.iamAction, on: IAMNode(type: resource.nodeType, id: resourceId))

            guard hasPermission else {
                req.logger.warning(
                    "\(resource.logName) exec access denied",
                    metadata: [
                        "resourceKind": .string(resource.kind.protocolValue),
                        LogMetadata.guestResourceIDKey(for: resource.kind): .string(
                            resourceId.uuidString),
                        "userId": .string(userId),
                    ])
                await req.recordAPIRequestAudit(
                    status: .forbidden,
                    force: true,
                    failOpen: true,
                    redactErrorDetails: true)
                try? await ws.send(
                    #"{"type":"error","message":"You do not have permission to exec into this \#(resource.displayName)"}"#
                )
                try? await ws.close(code: .policyViolation)
                return nil
            }

            return userId
        } catch {
            req.logger.error("Guest exec WebSocket handler error: \(error)")
            let status = (error as? any AbortError)?.status ?? .internalServerError
            await req.recordAPIRequestAudit(
                status: status,
                error: error,
                force: true,
                failOpen: true,
                redactErrorDetails: true)
            try? await ws.close(code: .unexpectedServerError)
            return nil
        }
    }
}
