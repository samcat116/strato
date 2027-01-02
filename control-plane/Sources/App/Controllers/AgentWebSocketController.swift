import Foundation
import X509
import Vapor
import StratoShared
import NIOCore
import NIOConcurrencyHelpers
import NIOWebSocket
import Fluent

struct AgentWebSocketController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let agentRoutes = routes.grouped("agent")
        agentRoutes.webSocket(
            "ws", maxFrameSize: .init(integerLiteral: AgentTransport.maxWebSocketFrameSize),
            onUpgrade: websocketHandler)
    }

    /// Frames received before authentication completes are buffered here and
    /// replayed once the agent's identity is established. Both auth paths hop
    /// actors/event loops before they know the agent name (mTLS additionally
    /// performs certificate chain verification), and the agent sends its
    /// register frame immediately after the upgrade — without this buffer that
    /// first frame would be dropped and registration would stall until the
    /// agent times out and reconnects.
    /// The value is intentionally not `Sendable`; `NIOLoopBound` is the checked
    /// proof that every access happens on the WebSocket's event loop.
    private final class MessageStateValue {
        var buffer: [Data] = []
        /// Total bytes held in `buffer`, checked against
        /// `maxPreAuthBufferBytes` so an unauthenticated peer cannot grow the
        /// buffer without bound while validation is in flight.
        var bufferedBytes = 0
        /// One bounded, serial consumer for authenticated frames. It replaces
        /// the old task-per-frame chain, whose waiting tasks retained an
        /// unbounded amount of output during slow async work.
        var frameProcessor: AgentWebSocketFrameProcessor?
    }

    private typealias MessageState = NIOLoopBound<MessageStateValue>

    /// Ceiling on bytes buffered for a connection whose authentication is
    /// still in flight. Legitimate pre-auth traffic is a register frame (a few
    /// KB), at most followed by an early observed-state report; 4 MiB covers
    /// both with orders-of-magnitude headroom. Without a cap, the route's
    /// 16 MiB max frame size would let an unauthenticated peer queue
    /// arbitrarily many large frames during the validation window.
    private static let maxPreAuthBufferBytes = 1 << 22

    /// Buffers a frame that arrived before authentication completed, closing
    /// the connection instead if the peer has exceeded the pre-auth cap.
    /// Runs on the WebSocket's event loop, like all `state` access.
    private func bufferPreAuthFrame(req: Request, ws: WebSocket, data: Data, state: MessageState) {
        state.value.bufferedBytes += data.count
        guard state.value.bufferedBytes <= Self.maxPreAuthBufferBytes else {
            req.logger.warning(
                "Closing agent WebSocket: pre-authentication buffer limit exceeded",
                metadata: ["bufferedBytes": .stringConvertible(state.value.bufferedBytes)])
            state.value.buffer.removeAll()
            _ = ws.close(code: .policyViolation)
            return
        }
        state.value.buffer.append(data)
    }

    // Non-async handler - runs on WebSocket's event loop
    private func websocketHandler(req: Request, ws: WebSocket) {
        guard req.application.openWebSockets.add(ws) else { return }

        // Register message handlers IMMEDIATELY (before any await) so no frame
        // can slip through while authentication is in flight.
        let state = MessageState(MessageStateValue(), eventLoop: ws.eventLoop)

        ws.onText { ws, _ in
            req.logger.warning("Rejecting text frame on Protobuf agent connection")
            _ = ws.close(code: .unacceptableData)
        }

        ws.onBinary { ws, buffer in
            let data = Data(buffer.readableBytesView)
            if let processor = state.value.frameProcessor {
                self.enqueueWebSocketMessage(req: req, ws: ws, data: data, processor: processor)
            } else {
                self.bufferPreAuthFrame(req: req, ws: ws, data: data, state: state)
            }
        }

        // Agents authenticate solely by SPIFFE/mTLS. There is no token path to
        // fall back to, so a control plane without SPIRE configured cannot
        // accept an agent at all — refuse naming the missing configuration
        // rather than holding the socket open against an auth path that can
        // never complete.
        guard let spireService = req.application.spireService else {
            rejectUnconfigured(req: req, ws: ws)
            return
        }

        Task {
            guard await spireService.isEnabled else {
                self.rejectUnconfigured(req: req, ws: ws)
                return
            }
            await self.handleMTLSAuthentication(req: req, ws: ws, spireService: spireService, state: state)
        }
    }

    /// Refuses a connection on a control plane with no SPIRE configuration.
    /// Distinct from a rejected identity: nothing the agent could present would
    /// succeed here, so this is operator misconfiguration and is logged as such.
    private func rejectUnconfigured(req: Request, ws: WebSocket) {
        req.logger.error(
            "Refusing agent WebSocket: agent authentication requires SPIRE, which is not configured")
        sendErrorResponse(
            ws: ws, requestId: "",
            error: "Agent authentication requires SPIRE, which is not configured on this control plane",
            logger: req.logger)
        Task { try? await ws.close(code: .policyViolation) }
    }

    /// Switch a connection from buffering to routing and replay any frames
    /// that arrived during authentication.
    /// Hops to the WebSocket's event loop, where all `state` access lives.
    private func activateMessageRouting(
        req: Request, ws: WebSocket, state: MessageState, agent: AuthenticatedAgent,
        processor: AgentWebSocketFrameProcessor
    ) {
        ws.eventLoop.execute {
            state.value.frameProcessor = processor
            if !state.value.buffer.isEmpty {
                req.logger.info(
                    "Processing \(state.value.buffer.count) buffered messages",
                    metadata: [LogMetadata.Key.agentName: .string(agent.name)]
                )
            }
            for data in state.value.buffer {
                self.enqueueWebSocketMessage(req: req, ws: ws, data: data, processor: processor)
            }
            state.value.buffer.removeAll()
            state.value.bufferedBytes = 0
        }
    }

    // MARK: - mTLS Authentication (SPIFFE/SPIRE)

    private func handleMTLSAuthentication(
        req: Request, ws: WebSocket, spireService: SPIREService, state: MessageState
    ) async {
        // The X-Forwarded-Client-Cert (XFCC) header is only trustworthy when the
        // request provably arrived through the pod-local Envoy sidecar. Envoy
        // terminates mTLS, applies SANITIZE_SET (stripping any client-supplied XFCC),
        // injects the verified client identity, and then dials the control plane over
        // loopback (127.0.0.1). A request carrying XFCC from any other peer never
        // passed through Envoy's certificate verification and is a spoofing attempt.
        if AgentMTLSAuthenticator.hasClientCertificate(req) {
            guard AgentMTLSAuthenticator.requestArrivedViaLocalSidecar(req) else {
                req.logger.warning(
                    "Rejecting X-Forwarded-Client-Cert from non-loopback peer (possible mTLS spoofing)",
                    metadata: [
                        "remoteAddress": .string(req.remoteAddress?.ipAddress ?? "unknown")
                    ])
                sendErrorResponse(
                    ws: ws, requestId: "", error: "Client certificate header not accepted from this source",
                    logger: req.logger)
                Task { try? await ws.close(code: .policyViolation) }
                return
            }

            guard
                let verified = await AgentMTLSAuthenticator.extractVerifiedSPIFFEID(
                    req: req, spireService: spireService)
            else {
                // extractVerifiedSPIFFEID already logged the specific failure
                sendErrorResponse(
                    ws: ws, requestId: "", error: "Invalid client certificate identity", logger: req.logger)
                Task { try? await ws.close(code: .unacceptableData) }
                return
            }

            do {
                _ = try await spireService.validateAgentIdentity(verified)
                guard let identity = verified.agentIdentity else {
                    throw SPIREServiceError.certificateValidationFailed(
                        "SPIFFE ID is not an agent identity: \(verified.uri)")
                }
                // The workload registry is authoritative for the mapping
                // (issue #491): a URI registered to a different principal is
                // rejected, and a first-seen agent identity is registered.
                try await WorkloadRegistry.requireAgentRegistration(identity: identity, on: req.db)

                req.logger.info(
                    "Agent authenticated via XFCC header (Envoy mTLS)",
                    metadata: [
                        LogMetadata.Key.agentIdentity: .string(verified.uri),
                        LogMetadata.Key.agentName: .string(identity.name),
                    ])

                // Continue with WebSocket setup using the validated identity.
                // The socket is keyed by the full SPIFFE ID, not the bare name,
                // which is unique only within a trust domain (issue #613).
                setupWebSocketConnection(
                    req: req, ws: ws,
                    agent: AuthenticatedAgent(identity: identity),
                    authMethod: "mTLS-XFCC", state: state)
            } catch {
                req.logger.error("SPIFFE ID validation failed: \(error)")
                sendErrorResponse(
                    ws: ws, requestId: "", error: "SPIFFE identity validation failed: \(error.localizedDescription)",
                    logger: req.logger)
                Task { try? await ws.close(code: .unacceptableData) }
            }
            return
        }

        // No client certificate was presented, and there is no token path to
        // downgrade to: mTLS is the only way an agent authenticates, so this is
        // always fatal. SPIRE_REQUIRE_CLIENT_CERT no longer softens it — with
        // token auth gone, a connection presenting no certificate carries no
        // credential at all.
        req.logger.error("mTLS required but no client certificate (X-Forwarded-Client-Cert) was presented")
        sendErrorResponse(
            ws: ws, requestId: "", error: "Client certificate required for agent authentication", logger: req.logger)
        Task { try? await ws.close(code: .unacceptableData) }
    }

    // The loopback-provenance check and XFCC extraction/verification live in
    // AgentMTLSAuthenticator, shared with the mTLS-authenticated artifact
    // download route (issue #493).

    /// Called only on the socket event loop. The processor has one consumer and
    /// a byte-bounded FIFO, preserving wire order without retaining one waiting
    /// task and full frame string per message.
    private func enqueueWebSocketMessage(
        req: Request, ws: WebSocket, data: Data, processor: AgentWebSocketFrameProcessor
    ) {
        switch processor.enqueue(data) {
        case .accepted, .closed:
            return
        case .overflow:
            req.logger.warning(
                "Closing agent WebSocket: authenticated frame queue limit exceeded",
                metadata: [
                    "frameBytes": .stringConvertible(data.count),
                    "queueLimitBytes": .stringConvertible(
                        AgentWebSocketFrameProcessor.defaultBufferLimitBytes),
                ])
            _ = ws.close(code: .policyViolation)
        }
    }

    private func handleWebSocketMessage(
        req: Request, ws: WebSocket, data: Data, agent: AuthenticatedAgent, inventorySessionID: UUID,
        agreement: NIOLockedValueBox<Strato_Agent_V1_ProtocolAgreement?>
    ) async {
        // The key every agent-scoped registry is stored under (sockets,
        // presence, routes, session ownership) — the full SPIFFE ID, never the
        // bare name. `identity.name` is for display and the register response.
        let agentKey = agent.identity.key
        let agentName = agent.name
        var messageType: String?
        do {
            let envelope = try WireProtocol.decodeEnvelope(data)
            messageType = envelope.type.rawValue
            // Never render a decoded Protobuf message: descriptions include secrets.
            req.logger.trace(
                "Processing WebSocket message",
                metadata: [
                    LogMetadata.Key.agentName: .string(agentName),
                    "messageLength": .stringConvertible(data.count),
                ])
            req.logger.debug(
                "Decoded message envelope",
                metadata: ["type": .string("\(envelope.type)"), LogMetadata.Key.agentName: .string(agentName)])

            if envelope.type != .agentRegister {
                guard let negotiated = agreement.withLockedValue({ $0 }) else {
                    throw AgentProtocolCompatibility.Failure.invalidSession
                }
                try AgentProtocolCompatibility.require(
                    envelope.requirements, agreement: negotiated,
                    offered: AgentProtocolCompatibility.localOffer)
            }
            switch envelope.type {
            case .agentRegister:
                guard envelope.requiredCapabilities.isEmpty else {
                    throw AgentProtocolCompatibility.Failure.unsupportedCapability
                }
                guard req.application.websocketManager.getConnection(agentKey: agentKey) === ws else { return }
                let message = try envelope.decode(as: AgentRegisterMessage.self)
                // Await registration in this serial frame handler. Draining
                // a predecessor must include its registration transaction.
                do {
                    // Site and organization scope come from the agent's
                    // enrollment row, resolved inside registerAgent: an SVID
                    // authenticates the node's identity but carries neither.
                    let agentUUID = try await withBackgroundSpan("agent register") {
                        try await req.agentService.registerAgent(
                            message, identity: agent.identity, inventorySessionID: inventorySessionID)
                    }

                    // Send registration response with the assigned UUID
                    let response = AgentRegisterResponseMessage(
                        requestId: message.requestID,
                        agentId: agentUUID.uuidString,
                        name: agentName,
                        agreement: try AgentProtocolCompatibility.negotiate(
                            local: AgentProtocolCompatibility.localOffer, remote: message.protocolOffer,
                            inventorySessionID: inventorySessionID)
                    )
                    agreement.withLockedValue { $0 = response.agreement }
                    self.sendMessage(ws: ws, message: response, logger: req.logger)

                    // Ring immediately on (re)registration so drift
                    // accumulated while the agent was away converges
                    // without waiting for its unconditional refetch.
                    await req.agentService.syncDesiredState(agentId: agentUUID.uuidString)
                } catch {
                    Telemetry.agentRegistrationFailed(reason: "register_error")
                    req.logger.error("Failed to register agent: \(error)")

                    // A protocol-version rejection is permanent until the
                    // agent is upgraded — classify it so the agent can stop
                    // its reconnect loop. Everything else stays unclassified
                    // (treated as transient; the agent retries with backoff).
                    let errorCode: String?
                    switch error {
                    case AgentServiceError.unsupportedProtocolVersion:
                        // Permanent until the binary is upgraded.
                        errorCode = ErrorMessage.ErrorCode.unsupportedProtocolVersion
                    case AgentServiceError.missingOrganizationScope:
                        // Permanent until an operator acts: this node has no
                        // enrollment carrying an org scope, and reconnecting
                        // will not create one. Classified as invalid_token so
                        // the agent stops its reconnect loop and exits with
                        // instructions rather than looping on an
                        // unrecognized code.
                        errorCode = ErrorMessage.ErrorCode.invalidToken
                    default:
                        errorCode = nil
                    }
                    self.sendErrorResponse(
                        ws: ws, requestId: message.requestID,
                        error: "Failed to register agent: \(error.localizedDescription)",
                        code: errorCode, logger: req.logger)
                    // Let the frame handler close forbidden connections after
                    // the registration error has been queued.
                    if (error as? any AbortError)?.status == .forbidden { throw error }
                }

            case .agentHeartbeat:
                let message = try envelope.decode(as: AgentHeartbeatMessage.self)
                // Off the serial frame lane: a slow heartbeat write must not
                // hold console and exec frames behind it (and overflow the
                // byte-bounded queue). The inventory-session fence makes a
                // late heartbeat from a superseded session a no-op.
                req.application.backgroundTasks.spawn {
                    do {
                        try await withBackgroundSpan("agent heartbeat") {
                            try await req.agentService.updateAgentHeartbeat(
                                message, fromAgentKey: agentKey, inventorySession: inventorySessionID)
                        }
                        self.sendSuccessResponse(
                            ws: ws, requestId: message.requestID, message: "Heartbeat acknowledged",
                            logger: req.logger)
                    } catch {
                        req.logger.error(
                            "Failed to update heartbeat",
                            metadata: [LogMetadata.Key.agentName: .string(agentName), "error": .string("\(error)")])
                        self.sendErrorResponse(
                            ws: ws, requestId: message.requestID, error: "Failed to update heartbeat",
                            logger: req.logger)
                    }
                }

            case .agentUnregister:
                let message = try envelope.decode(as: AgentUnregisterMessage.self)
                // Off the serial frame lane for the same reason as heartbeats.
                req.application.backgroundTasks.spawn {
                    do {
                        try await withBackgroundSpan("agent unregister") {
                            try await req.agentService.unregisterAgent(
                                message.agentID, fromAgentKey: agentKey, inventorySession: inventorySessionID)
                        }
                        self.sendSuccessResponse(
                            ws: ws, requestId: message.requestID, message: "Agent unregistered successfully",
                            logger: req.logger)
                    } catch {
                        req.logger.error(
                            "Failed to unregister agent",
                            metadata: [LogMetadata.Key.agentName: .string(agentName), "error": .string("\(error)")])
                        self.sendErrorResponse(
                            ws: ws, requestId: message.requestID, error: "Failed to unregister agent",
                            logger: req.logger)
                    }
                }

            case .success, .error:
                // Dropped, not correlated: the pending-request apparatus went
                // in STR-152, and the agent stopped sending these with the same
                // change. They are control-plane → agent frames now.
                //
                // An explicit arm rather than the `default:` below, because
                // that one *replies* with an error. A pre-STR-152 agent still
                // sends `error` from its console-connect failure path, so
                // during a rolling upgrade every failed console open would cost
                // a warning here and an error-level "control plane reported an
                // error" on the agent — noise about a frame we deliberately
                // ignore.
                req.logger.debug(
                    "Ignoring an uncorrelated response frame from an agent",
                    metadata: [
                        LogMetadata.Key.agentName: .string(agentName),
                        "type": .string(envelope.type.rawValue),
                    ])

            case .observedState:
                // Full observed-state report from a state-sync agent: updates
                // observed status/generation, settles convergence, confirms
                // deletions by absence (issue #260). Enqueued rather than
                // applied directly so same-agent reports apply in send order.
                let accepted = await req.agentService.acceptObservedStateReport(
                    envelope, bytes: data.count, fromAgentKey: agentKey, inventorySession: inventorySessionID)
                if accepted == nil {
                    // The next session starts with everything the agent knows,
                    // which includes a failure for as long as it lasts.
                    req.logger.warning(
                        "Closing agent WebSocket: too many observed-state reports are waiting",
                        metadata: [LogMetadata.Key.agentName: .string(agentName)])
                    try await ws.close(code: .policyViolation)
                }

            case .consoleData:
                // Route console data from agent to frontend
                let message = try envelope.decode(as: ConsoleDataMessage.self)
                if message.hasData {
                    let data = message.data
                    req.consoleSessionManager.routeToFrontend(
                        vmId: message.vmID,
                        sessionId: message.sessionID,
                        data: data,
                        fromAgentKey: agentKey
                    )
                }

            case .consoleConnected:
                let message = try envelope.decode(as: ConsoleConnectedMessage.self)
                req.logger.info(
                    "Console connected confirmation from agent",
                    metadata: [
                        LogMetadata.Key.vmID: .string(message.vmID),
                        LogMetadata.Key.sessionKind: .string("console"),
                        LogMetadata.Key.sessionID: .string(message.sessionID),
                    ])
                // Notify the frontend that the console is ready for input
                req.consoleSessionManager.notifyFrontendReady(
                    sessionId: message.sessionID, fromAgentKey: agentKey)

            case .consoleDisconnected:
                let message = try envelope.decode(as: ConsoleDisconnectedMessage.self)
                req.logger.info(
                    "Console disconnected from agent",
                    metadata: [
                        LogMetadata.Key.vmID: .string(message.vmID),
                        LogMetadata.Key.sessionKind: .string("console"),
                        LogMetadata.Key.sessionID: .string(message.sessionID),
                        "reason": .string(message.hasReason ? message.reason : "unknown"),
                    ])
                // Close the browser socket as well as cleaning up: this is the
                // only routable signal the agent has for "I could not open
                // that console", so dropping it here would leave the tab
                // waiting on a connection that will never come.
                req.consoleSessionManager.closeSession(
                    sessionId: message.sessionID, fromAgentKey: agentKey,
                    reason: message.optionalReason)

            case .guestExecStarted, .guestExecOutput, .guestExecExit:
                try await req.guestExecSessionManager.handleAgentMessage(envelope, fromAgentKey: agentKey)

            case .guestExecClosed:
                try await withBackgroundSpan("guest exec closed") {
                    let message = try envelope.decode(as: GuestExecClosedMessage.self)
                    if !(await req.vmCommandExecutionService.handleClosed(
                        sessionId: message.sessionID, fromAgentKey: agentKey,
                        reason: message.optionalReason))
                    {
                        try await req.guestExecSessionManager.handleAgentMessage(envelope, fromAgentKey: agentKey)
                    }
                }

            case .sandboxStreamOpened:
                try await req.application.sandboxStreams.receive(
                    envelope.decode(as: SandboxStreamOpenedMessage.self), fromAgentKey: agentKey)

            case .sandboxStreamData:
                try await req.application.sandboxStreams.receive(
                    envelope.decode(as: SandboxStreamDataMessage.self), fromAgentKey: agentKey)

            case .sandboxStreamWindow:
                try await req.application.sandboxStreams.receive(
                    envelope.decode(as: SandboxStreamWindowMessage.self), fromAgentKey: agentKey)

            case .sandboxStreamClose:
                try await req.application.sandboxStreams.receive(
                    envelope.decode(as: SandboxStreamCloseMessage.self), fromAgentKey: agentKey)

            case .guestExecRecordedState:
                let message = try envelope.decode(as: GuestExecRecordedStateMessage.self)
                await withBackgroundSpan("agent recorded command") {
                    _ = await req.vmCommandExecutionService.handleRecordedState(
                        message, fromAgentKey: agentKey)
                }

            case .guestExecRecordedAck:
                // Acknowledgements flow control plane -> agent only. Treat an
                // inbound ACK as an uncorrelated frame rather than reflecting
                // an error into the recorded-session stream.
                req.logger.debug(
                    "Ignoring recorded-session acknowledgement from agent",
                    metadata: ["agentName": .string(agentName)])

            case .sandboxLog:
                // Sandbox workload stdout/stderr line from the agent — push to
                // Loki. Skip entirely when Loki isn't deployed rather than
                // dropping the message downstream.
                guard req.application.lokiEnabled else {
                    break
                }
                let message = try envelope.decode(as: SandboxLogMessage.self)
                // Enqueue only: the ingestor's single serial consumer keeps
                // the agent's line order (Loki rejects out-of-order entries
                // per stream) and caches the per-line ownership check instead
                // of issuing a DB point query per line.
                req.application.sandboxLogIngestor.enqueue(message, fromAgentKey: agentKey)

            case .vmLog:
                // Handle VM log messages from agent - push to Loki.
                // Skip entirely when Loki isn't deployed rather than dropping the message downstream.
                guard req.application.lokiEnabled else {
                    break
                }
                let message = try envelope.decode(as: VMLogMessage.self)
                // Enqueue only, same as the sandbox path above: the ingestor's
                // single serial consumer keeps the agent's line order and
                // caches the ownership check, so a chatty guest no longer
                // costs one `VM.find` per line (issue #698).
                req.application.vmLogIngestor.enqueue(message, fromAgentKey: agentKey)

            default:
                req.logger.warning("Received unexpected message type from agent: \(envelope.type)")
                sendErrorResponse(
                    ws: ws, requestId: "", error: "Unexpected message type: \(envelope.type)", logger: req.logger)
            }

        } catch {
            if let abort = error as? Abort, abort.status == .forbidden {
                ws.eventLoop.execute { _ = ws.close(code: .policyViolation) }
                return
            }
            // Protocol errors are value-free; for anything else log only the
            // type, since rendering arbitrary errors could echo payload secrets.
            let reason: String
            switch error {
            case let error as AgentProtocolDecodeError: reason = "\(error)"
            case let error as AgentProtocolCompatibility.Failure: reason = "\(error)"
            default: reason = String(reflecting: type(of: error))
            }
            req.logger.error(
                "Failed to handle Protobuf WebSocket message",
                metadata: [
                    LogMetadata.Key.agentName: .string(agentName),
                    "type": .string(messageType ?? "undecoded"),
                    "frameBytes": .stringConvertible(data.count),
                    "reason": .string(reason),
                ])
            sendErrorResponse(
                ws: ws, requestId: "", error: "Failed to process Protobuf message",
                logger: req.logger)
        }
    }

    private func sendMessage<T: WebSocketMessage>(ws: WebSocket, message: T, logger: Logger) {
        do {
            let data = try WireProtocol.encodeEnvelope(message)
            ws.send(data)
        } catch {
            Telemetry.agentSendFailed(kind: "message")
            logger.error("Failed to send message to agent", metadata: ["error": .string("\(error)")])
        }
    }

    private func sendSuccessResponse(ws: WebSocket, requestId: String, message: String, logger: Logger) {
        do {
            let response = SuccessMessage(requestId: requestId, message: message)
            let data = try WireProtocol.encodeEnvelope(response)
            ws.send(data)
        } catch {
            Telemetry.agentSendFailed(kind: "success")
            logger.error(
                "Failed to send success response to agent",
                metadata: [
                    LogMetadata.Key.requestID: .string(requestId),
                    "error": .string("\(error)"),
                ])
        }
    }

    private func sendErrorResponse(ws: WebSocket, requestId: String, error: String, code: String? = nil, logger: Logger)
    {
        do {
            let response = ErrorMessage(requestId: requestId, error: error, code: code)
            let data = try WireProtocol.encodeEnvelope(response)
            ws.send(data)
        } catch {
            Telemetry.agentSendFailed(kind: "error")
            logger.error(
                "Failed to send error response to agent",
                metadata: [
                    LogMetadata.Key.requestID: .string(requestId),
                    "error": .string("\(error)"),
                ])
        }
    }

    // MARK: - WebSocket Connection Setup (shared by both auth methods)

    /// Set up WebSocket connection - MUST be called from WebSocket's event loop
    /// This method schedules the actual setup on the event loop to ensure handlers are registered correctly.
    /// Message handlers were already registered (buffering) at upgrade time; this
    /// registers close handling, records the connection, and switches the
    /// connection from buffering to routing.
    static func certificateExpiry(req: Request) -> Date? {
        guard let header = req.headers.first(name: "X-Forwarded-Client-Cert"),
            let hop = XFCCElement.parseNearestHop(header: header),
            let pem = hop.certPEM ?? hop.chainPEM,
            let end = pem.range(of: "-----END CERTIFICATE-----"),
            let certificate = try? Certificate(pemEncoded: String(pem[..<end.upperBound]))
        else { return nil }
        return certificate.notValidAfter
    }

    private func setupWebSocketConnection(
        req: Request, ws: WebSocket, agent: AuthenticatedAgent, authMethod: String, state: MessageState
    ) {
        // Every registry below is keyed by the agent's full SPIFFE ID: with a
        // trust domain per organization two orgs may each run an `agent-1`, and
        // a name-keyed socket map would cross their wires (issue #613). The
        // bare name stays in log metadata, where it is what an operator reads.
        let agentKey = agent.identity.key
        let agentName = agent.name

        // Execute on the WebSocket's event loop to avoid NIOLoopBound precondition failures
        ws.eventLoop.execute {
            guard !ws.isClosed else { return }
            req.logger.info(
                "Setting up WebSocket connection",
                metadata: [
                    LogMetadata.Key.agentName: .string(agentName),
                    "authMethod": .string(authMethod),
                ])

            // Allocated locally, never supplied by the peer or looked up from
            // the identity after a delayed frame crosses a reconnect.
            let inventorySessionID = UUID()
            let agreement = NIOLockedValueBox<Strato_Agent_V1_ProtocolAgreement?>(nil)
            let processor = AgentWebSocketFrameProcessor { data in
                await self.handleWebSocketMessage(
                    req: req, ws: ws, data: data, agent: agent, inventorySessionID: inventorySessionID,
                    agreement: agreement)
            }

            // The mTLS handshake authenticates one credential, not every future
            // credential the agent rotates. End this socket at its leaf deadline
            // so normal reconnect presents the current SVID.
            let expiry = Self.certificateExpiry(req: req)
            let expiryTask = expiry.map { deadline in
                ws.eventLoop.scheduleTask(
                    in: .nanoseconds(Int64(max(0, deadline.timeIntervalSinceNow) * 1_000_000_000))
                ) {
                    _ = processor.stopAndDiscard()
                    _ = ws.close(code: .policyViolation)
                }
            }

            let authorityTask = Task {
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(20))
                        guard !Task.isCancelled else { return }
                        try await withBackgroundSpan("agent registration check") {
                            try await WorkloadRegistry.requireAgentRegistration(identity: agent.identity, on: req.db)
                        }
                        guard !Task.isCancelled else { return }
                        if let spire = req.application.spireService,
                            let identity = SPIFFEIdentity(uri: agent.identity.key)
                        {
                            _ = try await spire.validateAgentIdentity(identity)
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        _ = processor.stopAndDiscard()
                        ws.eventLoop.execute { _ = ws.close(code: .policyViolation) }
                        return
                    }
                }
            }

            ws.onClose.whenComplete { result in
                expiryTask?.cancel()
                authorityTask.cancel()
                switch result {
                case .success:
                    req.logger.info(
                        "Agent WebSocket connection closed normally",
                        metadata: [
                            LogMetadata.Key.agentName: .string(agentName),
                            "authMethod": .string(authMethod),
                        ])
                case .failure(let error):
                    req.logger.error(
                        "Agent WebSocket connection closed with error: \(error)",
                        metadata: [
                            LogMetadata.Key.agentName: .string(agentName),
                            "authMethod": .string(authMethod),
                        ])
                }

                // Frames accepted before EOF belong ahead of disconnect
                // cleanup. In particular, final exec output/exit must reach
                // the browser before its session is torn down. Tracked, because
                // this uses the database, which shutdown closes. When shutdown
                // can't wait any longer, the frames that are left are dropped.
                req.application.backgroundTasks.spawn {
                    await authorityTask.value
                    await withTaskCancellationHandler {
                        await processor.finishAndDrain()
                    } onCancel: {
                        _ = processor.stopAndDiscard()
                    }
                    guard !Task.isCancelled else { return }
                    guard
                        req.application.websocketManager.removeClosedConnection(
                            agentKey: agentKey, ifCurrent: ws)
                    else {
                        req.logger.debug(
                            "Closed WebSocket was already superseded; skipping agent cleanup",
                            metadata: [LogMetadata.Key.agentName: .string(agentName)])
                        return
                    }

                    req.application.consoleSessionManager.closeAllSessions(
                        forAgent: agentKey, reason: "agent disconnected")
                    req.application.agentSessionRelay.agentLost(
                        agentKey: agentKey, reason: "agent disconnected")
                    await req.application.guestExecSessionManager.closeAllSessions(
                        forAgent: agentKey, reason: "agent disconnected")
                    guard !Task.isCancelled else { return }
                    await req.application.sandboxStreams.closeAll(
                        forAgent: agentKey, reason: "agent disconnected")
                    guard !Task.isCancelled else { return }
                    await req.agentService.removeAgent(agentKey, inventorySession: inventorySessionID)
                }
            }

            // Store WebSocket for this agent. If this reconnect superseded a
            // still-open prior socket, its console and guest-exec sessions are
            // now stale (a fresh agent process owns none of their guest-side
            // processes) and the delayed close will skip them — tear them down
            // here so their browsers don't sit on frozen terminals. Captured
            // commands stay pending because this replica cannot tell whether a
            // terminal frame from either connection generation is in flight.
            let previousProcessor = req.application.websocketManager.setConnection(
                agentKey: agentKey, websocket: ws, frameProcessor: processor)

            if let previousProcessor {
                Task {
                    // The old socket may have queued its final exit frame
                    // before closing. Drain it before removing the old
                    // interactive sessions, then activate this generation.
                    await previousProcessor.finishAndDrain()
                    guard req.application.websocketManager.getConnection(agentKey: agentKey) === ws
                    else { return }
                    req.application.consoleSessionManager.closeAllSessions(
                        forAgent: agentKey, reason: "agent reconnected")
                    req.application.agentSessionRelay.agentLost(
                        agentKey: agentKey, reason: "agent reconnected")
                    await req.application.guestExecSessionManager.closeAllSessions(
                        forAgent: agentKey, reason: "agent reconnected")
                    await req.application.sandboxStreams.closeAll(
                        forAgent: agentKey, reason: "agent reconnected")
                    self.activateMessageRouting(
                        req: req, ws: ws, state: state, agent: agent, processor: processor)
                }
            } else {
                self.activateMessageRouting(
                    req: req, ws: ws, state: state, agent: agent, processor: processor)
            }

            // The registration frame associates the persisted agent id and
            // refreshes both presence and the short-lived socket route. Until
            // then the authenticated socket is local but does not advertise a
            // cross-replica command-delivery route.

            req.logger.info(
                "Agent WebSocket connection established via \(authMethod)",
                metadata: [
                    LogMetadata.Key.agentName: .string(agentName)
                ])
        }
    }
}
