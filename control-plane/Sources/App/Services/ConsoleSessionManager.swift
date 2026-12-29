import Foundation
import Vapor
import StratoShared
import NIOConcurrencyHelpers
import NIOWebSocket

/// Manages console sessions between frontend WebSockets and agents
/// This is NOT an actor to avoid event loop conflicts with NIO WebSockets
///
/// Safety: `app` is immutable and every access to the four mutable maps is
/// inside `lock`. WebSockets may leave the map, but this manager invokes them
/// only through their event-loop-safe APIs.
final class ConsoleSessionManager: @unchecked Sendable {
    private let lock = NIOLock()
    private let app: Application

    /// Maps sessionId -> frontend WebSocket
    private var frontendConnections: [String: WebSocket] = [:]

    /// Maps sessionId -> bounded, ordered output toward the browser (STR-330).
    /// Absent only for sessions created without a socket (unit tests).
    private var outputs: [String: BoundedBrowserOutput] = [:]

    /// Maps sessionId -> this session's slot under the replica-wide ceiling.
    private var leases: [String: InteractiveSessionLease] = [:]

    /// Maps sessionId -> ConsoleSessionInfo
    private var sessions: [String: ConsoleSessionInfo] = [:]

    /// Maps vmId -> Set of sessionIds (multiple users can view same console)
    private var vmSessions: [String: Set<String>] = [:]

    /// Graphics sessions minted by `POST .../console/vnc` but not yet attached
    /// (issue #566). The serial console upgrades in one step and never lands
    /// here.
    private var pendingSessions: [String: PendingConsoleSession] = [:]

    /// How long a minted graphics session may go unattached. Long enough for a
    /// browser to open a socket, short enough that an abandoned mint cannot be
    /// replayed later.
    static let pendingSessionTTL: TimeInterval = 60

    struct ConsoleSessionInfo: Sendable {
        let sessionId: String
        let vmId: String
        let agentKey: String
        let userId: String?
        /// Which of the VM's consoles this session carries. The agent needs it
        /// to pick a socket; the control plane keeps it for logs and so a
        /// graphics session is never confused with a serial one.
        let stream: ConsoleStream
        let createdAt: Date
        /// Whether the browser has been told the console is live.
        ///
        /// This is what decides whether a teardown may still explain itself: a
        /// failure *before* ready arrives on a socket nobody has claimed, so
        /// the reason can be written to it. After ready the socket belongs to
        /// the console's own protocol — noVNC in the graphics case — and a text
        /// frame injected there would be read as part of the byte stream.
        var readyNotified: Bool = false
    }

    /// A minted-but-not-yet-attached graphics session.
    struct PendingConsoleSession: Sendable {
        let sessionId: String
        let vmId: String
        let agentKey: String
        let userId: String
        let expiresAt: Date
    }

    init(app: Application) {
        self.app = app
    }

    // MARK: - Session Management

    /// Register a new console session.
    ///
    /// The serial console has exactly one owner per VM (STR-330). The agent
    /// already evicts the previous serial bridge when a new connect arrives,
    /// but until now the previous browser was never told: its tab sat on a
    /// silent terminal. Registering a new serial session therefore supersedes
    /// any earlier one *visibly* — the old browser gets a final `error:` line
    /// naming the takeover and a close — and removes it here, so the control
    /// plane and the agent agree on who owns the console. The graphics console
    /// is exempt: QEMU multiplexes RFB clients, so a second viewer is
    /// supported rather than stale.
    ///
    /// Throws `ConsoleSessionError.capacityExceeded` when the replica-wide
    /// interactive ceiling refuses the session; nothing is registered or
    /// superseded then.
    func createSession(
        sessionId: String,
        vmId: String,
        agentKey: String,
        userId: String?,
        stream: ConsoleStream = .serial,
        websocket: WebSocket?,
        outputSink: (any BrowserFrameSink)? = nil
    ) throws {
        let kind: InteractiveSessionKind = stream == .vnc ? .graphicsConsole : .serialConsole
        guard let lease = app.interactiveSessionAdmission.admit(kind) else {
            throw ConsoleSessionError.capacityExceeded
        }
        let output = makeOutput(sessionId: sessionId, websocket: websocket, sink: outputSink)

        let superseded = lock.withLock { () -> [RemovedConsoleSession] in
            var superseded: [RemovedConsoleSession] = []
            if stream == .serial {
                let previous = (vmSessions[vmId] ?? []).filter { sessions[$0]?.stream == .serial }
                for previousId in previous {
                    if let removed = removeSessionLocked(sessionId: previousId) {
                        superseded.append(removed)
                    }
                }
            }

            let sessionInfo = ConsoleSessionInfo(
                sessionId: sessionId,
                vmId: vmId,
                agentKey: agentKey,
                userId: userId,
                stream: stream,
                createdAt: Date()
            )

            sessions[sessionId] = sessionInfo
            if let websocket {
                frontendConnections[sessionId] = websocket
            }
            if let output {
                outputs[sessionId] = output
            }
            leases[sessionId] = lease
            vmSessions[vmId, default: []].insert(sessionId)
            return superseded
        }

        for removed in superseded {
            app.logger.info(
                "Serial console superseded by a newer session",
                metadata: [
                    "strato.session.kind": .string("console"),
                    "strato.session.id": .string(removed.session.sessionId),
                    "strato.vm.id": .string(vmId),
                    "supersededBy": .string(sessionId),
                ])
            removed.close(reason: Self.supersededReason, code: .normalClosure)
        }

        app.logger.info(
            "Console session created",
            metadata: [
                "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                "strato.vm.id": .string(vmId),
                "strato.agent.identity": .string(agentKey),
            ])
    }

    /// What a serial viewer is told when a newer session takes the console.
    /// Also the reason the agent reports for the bridge it evicts.
    static let supersededReason = "This console was opened in another session; it is now connected there"

    /// Bounded output for a session whose browser socket (or test sink) is
    /// known. A failure ends the session: see `abortSession`.
    private func makeOutput(
        sessionId: String, websocket: WebSocket?, sink: (any BrowserFrameSink)?
    ) -> BoundedBrowserOutput? {
        guard let sink = sink ?? websocket.map({ WebSocketFrameSink(websocket: $0) }) else { return nil }
        return BoundedBrowserOutput(sink: sink, admission: app.interactiveSessionAdmission) {
            [weak self] failure in
            self?.abortSession(sessionId: sessionId, failure: failure)
        }
    }

    // MARK: - Pending graphics sessions (issue #566)

    /// Mint a graphics session for a request that has already passed every
    /// check. Returns it (including `expiresAt`) for the 201 response.
    ///
    /// The graphics console is minted over HTTP and attached separately, unlike
    /// the serial console which upgrades in one step. The reason is error
    /// reporting: a display can be unavailable for several distinct reasons —
    /// the VM was created headless, its agent is too old, its socket lives on
    /// another replica — and each deserves a status code the client can act on.
    /// Reported instead as a text frame on an already-upgraded socket, they
    /// would all reach noVNC as an unexplained disconnect.
    func createPendingVNCSession(
        vmId: String,
        agentKey: String,
        userId: String,
        now: Date = Date()
    ) -> PendingConsoleSession {
        let session = PendingConsoleSession(
            sessionId: UUID().uuidString,
            vmId: vmId,
            agentKey: agentKey,
            userId: userId,
            expiresAt: now.addingTimeInterval(Self.pendingSessionTTL)
        )

        lock.withLock {
            sweepExpiredPendingLocked(now: now)
            pendingSessions[session.sessionId] = session
        }

        app.logger.info(
            "Graphics console session minted",
            metadata: [
                "strato.session.kind": .string("console"), "strato.session.id": .string(session.sessionId),
                "strato.vm.id": .string(vmId),
                "strato.agent.identity": .string(agentKey),
            ])
        return session
    }

    /// Consume a pending graphics session and bind the browser WebSocket to it.
    ///
    /// Single-use, and validated against the VM and the user it was minted for:
    /// the session id is the only credential on the attach URL, so a leaked one
    /// must not let a different user — or a different VM's tab — attach.
    ///
    /// `websocket` is optional only so unit tests can drive the lifecycle
    /// without a live socket; the controller always passes one.
    @discardableResult
    func attachVNCSession(
        sessionId: String,
        vmId: String,
        userId: String,
        websocket: WebSocket?,
        outputSink: (any BrowserFrameSink)? = nil,
        now: Date = Date()
    ) throws -> PendingConsoleSession {
        guard let lease = app.interactiveSessionAdmission.admit(.graphicsConsole) else {
            throw ConsoleSessionError.capacityExceeded
        }
        let output = makeOutput(sessionId: sessionId, websocket: websocket, sink: outputSink)
        let attached: Result<PendingConsoleSession, any Error> = lock.withLock {
            Result {
                try attachVNCSessionLocked(
                    sessionId: sessionId, vmId: vmId, userId: userId, websocket: websocket, output: output,
                    lease: lease, now: now)
            }
        }
        let session: PendingConsoleSession
        switch attached {
        case .success(let value):
            session = value
        case .failure(let error):
            lease.release()
            throw error
        }

        app.logger.info(
            "Graphics console session attached",
            metadata: [
                "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                "strato.vm.id": .string(session.vmId),
                "strato.agent.identity": .string(session.agentKey),
            ])
        return session
    }

    /// Caller holds `lock`.
    private func attachVNCSessionLocked(
        sessionId: String,
        vmId: String,
        userId: String,
        websocket: WebSocket?,
        output: BoundedBrowserOutput?,
        lease: InteractiveSessionLease,
        now: Date
    ) throws -> PendingConsoleSession {
        if sessions[sessionId] != nil {
            throw ConsoleSessionError.alreadyAttached(sessionId)
        }
        guard let pending = pendingSessions[sessionId] else {
            sweepExpiredPendingLocked(now: now)
            throw ConsoleSessionError.sessionNotFound(sessionId)
        }
        guard pending.expiresAt > now else {
            pendingSessions.removeValue(forKey: sessionId)
            throw ConsoleSessionError.sessionExpired(sessionId)
        }
        // Compare as UUIDs so casing differences between the minted id and
        // the path parameter cannot cause a false mismatch.
        let vmMatches = UUID(uuidString: pending.vmId) == UUID(uuidString: vmId)
        let userMatches = UUID(uuidString: pending.userId) == UUID(uuidString: userId)
        guard vmMatches, userMatches else {
            throw ConsoleSessionError.sessionMismatch(sessionId)
        }

        pendingSessions.removeValue(forKey: sessionId)
        sessions[sessionId] = ConsoleSessionInfo(
            sessionId: sessionId,
            vmId: pending.vmId,
            agentKey: pending.agentKey,
            userId: pending.userId,
            stream: .vnc,
            createdAt: now
        )
        if let websocket {
            frontendConnections[sessionId] = websocket
        }
        if let output {
            outputs[sessionId] = output
        }
        leases[sessionId] = lease
        vmSessions[pending.vmId, default: []].insert(sessionId)
        return pending
    }

    /// Drop pending sessions past their TTL. Lazy rather than timer-driven:
    /// mints are rare, so sweeping on each one is cheaper than a background
    /// task and has no lifecycle of its own. Caller holds the lock.
    private func sweepExpiredPendingLocked(now: Date) {
        pendingSessions = pendingSessions.filter { $0.value.expiresAt > now }
    }

    /// Everything a removed session held, captured under the lock so the
    /// browser can be told and closed after it is released.
    struct RemovedConsoleSession {
        let session: ConsoleSessionInfo
        let websocket: WebSocket?

        /// Tell the browser why, where its stream still allows it, then close.
        ///
        /// The serial frontend renders `error: ` lines at any point, so a serial
        /// session always gets its reason. A graphics session gets one only
        /// before `ready`: after it the socket is noVNC's, and a text frame
        /// would be read as part of the RFB stream.
        ///
        /// The close always arms the stalled-peer deadline. The session is
        /// already unregistered, so no later output can reach the overflow
        /// teardown: a browser that stopped reading would otherwise keep its
        /// socket, its queued writes, and their share of the replica budget
        /// for as long as it stays silent.
        func close(reason: String?, code: WebSocketErrorCode) {
            guard let websocket else { return }
            if let reason {
                switch session.stream {
                case .vnc:
                    if !session.readyNotified { websocket.send(ConsoleSessionManager.errorControlFrame(reason)) }
                default:
                    websocket.send("error: \(reason)")
                }
            }
            websocket.closeAbandoningStalledPeer(code: code)
        }
    }

    /// Caller holds `lock`. Removes every trace of the session and returns
    /// what the caller needs to finish tearing it down outside the lock.
    private func removeSessionLocked(sessionId: String) -> RemovedConsoleSession? {
        guard let sessionInfo = sessions.removeValue(forKey: sessionId) else { return nil }
        let websocket = frontendConnections.removeValue(forKey: sessionId)
        outputs.removeValue(forKey: sessionId)?.close()
        leases.removeValue(forKey: sessionId)?.release()
        vmSessions[sessionInfo.vmId]?.remove(sessionId)
        if vmSessions[sessionInfo.vmId]?.isEmpty == true {
            vmSessions.removeValue(forKey: sessionInfo.vmId)
        }
        app.logger.info(
            "Console session removed",
            metadata: [
                "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                "strato.vm.id": .string(sessionInfo.vmId),
            ])
        return RemovedConsoleSession(session: sessionInfo, websocket: websocket)
    }

    /// Remove a console session
    func removeSession(sessionId: String) {
        _ = lock.withLock { removeSessionLocked(sessionId: sessionId) }
    }

    /// End a session whose browser output overflowed or failed (STR-330).
    ///
    /// The session leaves the registry first, so no further agent output is
    /// routed to it and nothing stays registered for a dead socket. The agent
    /// is told to tear down its bridge — the browser socket's own close
    /// handler cannot do that any more, because it finds the session gone —
    /// and the browser socket is closed without waiting on a peer that may
    /// never read again.
    func abortSession(sessionId: String, failure: BoundedBrowserOutput.Failure) {
        guard let removed = lock.withLock({ removeSessionLocked(sessionId: sessionId) }) else { return }
        let kind: InteractiveSessionKind = removed.session.stream == .vnc ? .graphicsConsole : .serialConsole
        Telemetry.interactiveOutputAborted(kind: kind.rawValue, reason: failure.telemetryReason)
        app.logger.warning(
            "Closing console session: browser output \(failure.telemetryReason)",
            metadata: [
                "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                "strato.vm.id": .string(removed.session.vmId),
                "strato.agent.identity": .string(removed.session.agentKey),
            ])
        removed.close(
            reason: failure.userMessage,
            code: failure == .sessionBudgetExceeded || failure == .replicaBudgetExceeded
                ? .messageTooLarge : .unexpectedServerError)
        disconnectAgent(from: removed.session)
    }

    /// End a session whose browser may no longer have it (#1949).
    ///
    /// Leaves the registry first, like `abortSession`: waiting for the browser
    /// to answer the close would let one that never does keep the console.
    func revokeSession(sessionId: String, reason: String) {
        guard let removed = lock.withLock({ removeSessionLocked(sessionId: sessionId) }) else { return }
        removed.close(reason: reason, code: .policyViolation)
        disconnectAgent(from: removed.session)
    }

    /// Tell the agent to tear down the bridge of a session that has already
    /// left the registry.
    private func disconnectAgent(from session: ConsoleSessionInfo) {
        let sessionId = session.sessionId
        let message = ConsoleDisconnectMessage(vmId: session.vmId, sessionId: sessionId)
        let agentKey = session.agentKey
        Task { [weak self] in
            do {
                try await self?.sendMessageToAgent(message, agentKey: agentKey)
            } catch {
                self?.app.logger.warning(
                    "Could not tell the agent to close a console session: \(error)",
                    metadata: [
                        "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                    ])
            }
        }
    }

    /// Agent-initiated session teardown, closing the browser socket with the
    /// agent's reason.
    ///
    /// Without this a console the agent could not open leaves the browser
    /// waiting forever: the agent's failure reply is an `ErrorMessage`
    /// correlated by `requestId`, and console connects are sent fire-and-forget
    /// with no pending request to match it against, so it is dropped. The
    /// disconnect notification is a stream event keyed by `sessionId`, which
    /// does route — so it is what carries the bad news to the browser.
    ///
    /// The reason must travel as a **data** frame, not on the close frame:
    /// WebSocketKit's `close(code:)` writes a two-byte status code and nothing
    /// else, so a browser's `event.reason` is always empty and noVNC's
    /// `disconnect` event carries nothing either. Sending it as data is the
    /// only way the text reaches anyone.
    ///
    /// It is sent only *before* `ready`, which is exactly when these failures
    /// happen. After ready the socket belongs to the console's own protocol —
    /// injecting a text frame into a live RFB stream would be worse than
    /// staying quiet — and a post-ready teardown is an ordinary disconnect the
    /// UI already reports.
    func closeSession(sessionId: String, fromAgentKey agentKey: String, reason: String?) {
        // A browser-initiated teardown gets here too, with the socket already
        // closing; closing it again is a no-op.
        let removed = lock.withLock { () -> RemovedConsoleSession? in
            guard let session = sessions[sessionId] else { return nil }
            guard session.agentKey == agentKey else { return nil }
            return removeSessionLocked(sessionId: sessionId)
        }
        guard let removed else {
            // Unknown is ordinary — the browser left first, or a newer serial
            // session already superseded this one — so only a known session
            // owned by a different agent is worth a warning.
            removeSession(sessionId: sessionId, fromAgentKey: agentKey)
            return
        }
        removed.close(reason: reason, code: .normalClosure)
        if let reason {
            app.logger.debug(
                "Console session closed by agent",
                metadata: [
                    "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                    "reason": .string(reason),
                ])
        }
    }

    /// Agent-initiated session teardown (the agent reported its console
    /// disconnected). Verify the reporting agent owns the session before
    /// removing it, so a compromised agent cannot tear down another session by
    /// guessing its (random) id. The frontend-initiated `removeSession` needs
    /// no such check — a browser can only ever close its own session.
    func removeSession(sessionId: String, fromAgentKey agentKey: String) {
        let owner = lock.withLock { sessions[sessionId]?.agentKey }
        guard let owner else {
            app.logger.debug(
                "Console disconnect for a session that is already gone",
                metadata: [
                    "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                    "strato.agent.identity": .string(agentKey),
                ])
            return
        }
        guard owner == agentKey else {
            app.logger.warning(
                "Dropping console disconnect from an agent that does not own the session",
                metadata: [
                    "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                    "strato.agent.identity": .string(agentKey),
                ])
            return
        }
        removeSession(sessionId: sessionId)
    }

    /// Get session info
    func getSession(sessionId: String) -> ConsoleSessionInfo? {
        lock.withLock {
            sessions[sessionId]
        }
    }

    /// Get all sessions for a VM
    func getSessionsForVM(vmId: String) -> [ConsoleSessionInfo] {
        lock.withLock {
            guard let sessionIds = vmSessions[vmId] else { return [] }
            return sessionIds.compactMap { sessions[$0] }
        }
    }

    /// Check if session exists
    func hasSession(sessionId: String) -> Bool {
        lock.withLock {
            sessions[sessionId] != nil
        }
    }

    /// Tear down every console session targeting `agentKey` because its
    /// socket is gone (crash, network drop, or graceful unregister). Each
    /// attached browser gets a terminal error frame and a close — instead of
    /// a silently frozen terminal whose keystrokes go nowhere.
    func closeAllSessions(forAgent agentKey: String, reason: String) {
        let closed: [RemovedConsoleSession] = lock.withLock {
            // Minted-but-unattached graphics sessions go too: the socket they
            // were minted against is gone, so attaching one later could only
            // fail — and it would fail after the upgrade, where saying why is
            // hardest.
            pendingSessions = pendingSessions.filter { $0.value.agentKey != agentKey }
            let doomed = sessions.values.filter { $0.agentKey == agentKey }.map(\.sessionId)
            return doomed.compactMap { removeSessionLocked(sessionId: $0) }
        }

        for removed in closed {
            app.logger.info(
                "Closed console session: agent disconnected",
                metadata: [
                    "strato.session.kind": .string("console"),
                    "strato.session.id": .string(removed.session.sessionId),
                    "strato.agent.identity": .string(agentKey),
                ])
            // Historical behavior, kept: every stream gets the reason here,
            // including a live graphics session.
            guard let websocket = removed.websocket else { continue }
            websocket.send("error: \(reason)")
            websocket.closeAbandoningStalledPeer(code: .normalClosure)
        }
    }

    // MARK: - Data Routing

    /// Resolve the browser socket for an agent-reported console event, but only
    /// when the reporting agent owns the session. Without this an agent that
    /// learned another session's (random) id could inject console bytes into,
    /// or signal readiness on, a session it does not host. Mirrors the
    /// ownership gate `GuestExecSessionManager.frontendConnection` enforces.
    private func frontendConnection(
        sessionId: String, fromAgentKey agentKey: String, event: String
    ) -> BoundedBrowserOutput? {
        let (session, output) = lock.withLock {
            (sessions[sessionId], outputs[sessionId])
        }
        guard let session else {
            app.logger.debug(
                "Console \(event) for unknown session",
                metadata: [
                    "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                    "strato.agent.identity": .string(agentKey),
                ])
            return nil
        }
        guard session.agentKey == agentKey else {
            app.logger.warning(
                "Dropping console \(event) from an agent that does not own the session",
                metadata: [
                    "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                    "strato.agent.identity": .string(agentKey),
                    "strato.agent.session.identity": .string(session.agentKey),
                ])
            return nil
        }
        return output
    }

    /// Route console data from agent to frontend(s)
    func routeToFrontend(vmId: String, sessionId: String, data: Data, fromAgentKey agentKey: String) {
        guard let output = frontendConnection(sessionId: sessionId, fromAgentKey: agentKey, event: "data")
        else {
            return
        }

        // Bounded and ordered: a browser that cannot keep up ends its session
        // rather than growing this replica's memory (STR-330).
        output.send(.binary([UInt8](data)))
    }

    /// Notify the frontend that the console is ready for input
    func notifyFrontendReady(sessionId: String, fromAgentKey agentKey: String) {
        guard let output = frontendConnection(sessionId: sessionId, fromAgentKey: agentKey, event: "ready")
        else {
            return
        }

        app.logger.info(
            "Notifying frontend that console is ready",
            metadata: [
                "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
            ])

        // The serial console's frontend parses the bare string `ready`; the
        // graphics console uses the JSON control frames the exec path
        // established, because once noVNC owns the socket it treats every text
        // frame as its own and an unstructured one is unparseable.
        let stream = lock.withLock { () -> ConsoleStream in
            sessions[sessionId]?.readyNotified = true
            return sessions[sessionId]?.stream ?? .serial
        }
        output.send(.text(stream == .vnc ? Self.readyControlFrame : "ready"))
    }

    /// The last control frame the graphics console sends. Everything after it
    /// is RFB: noVNC is attached to the socket by then and would read a later
    /// text frame as part of its own stream, so a post-ready failure closes the
    /// socket without explanation rather than corrupting it.
    static let readyControlFrame = #"{"type":"ready"}"#

    private struct ErrorControlFrame: Encodable {
        let type = "error"
        let message: String
    }

    /// A pre-ready failure, in the same JSON shape.
    ///
    /// Encoded rather than interpolated: these messages now carry text the
    /// *agent* wrote, and hand-rolled escaping that covers `\` and `"` still
    /// emits invalid JSON for a reason containing a newline — which the
    /// frontend would silently drop in its parse `catch`, turning an
    /// explanatory failure back into a blank one.
    static func errorControlFrame(_ message: String) -> String {
        guard let data = try? JSONEncoder().encode(ErrorControlFrame(message: message)),
            let json = String(data: data, encoding: .utf8)
        else {
            return #"{"type":"error","message":"Console unavailable"}"#
        }
        return json
    }

    /// Route user input from frontend to agent
    func routeToAgent(sessionId: String, data: Data) async throws {
        let sessionInfo: ConsoleSessionInfo? = lock.withLock {
            sessions[sessionId]
        }

        guard let session = sessionInfo else {
            throw ConsoleSessionError.sessionNotFound(sessionId)
        }

        // Send console data to agent via AgentService
        let message = ConsoleDataMessage(
            vmId: session.vmId,
            sessionId: sessionId,
            rawData: data
        )

        try await sendMessageToAgent(message, agentKey: session.agentKey)
    }

    /// Send console connect message to agent
    /// Ask the agent to open the console bridge for a registered session.
    ///
    /// The registry check and the send happen under the registry lock, the
    /// same lock a serial takeover holds while it supersedes the previous
    /// session (STR-330). Without that, a superseded controller that had not
    /// yet dispatched its connect could send it after the newer session's,
    /// and the agent — which evicts the previous serial bridge on every
    /// connect — would evict the new owner and leave neither browser
    /// connected. Returns false, sending nothing, when the session is no
    /// longer registered.
    @discardableResult
    func sendConsoleConnect(
        sessionId: String, vmId: String, agentKey: String, stream: ConsoleStream = .serial
    ) async throws -> Bool {
        let message = ConsoleConnectMessage(
            vmId: vmId,
            sessionId: sessionId,
            stream: stream
        )

        let dispatched = try lock.withLock { () throws -> Bool in
            guard sessions[sessionId] != nil else { return false }
            try sendMessageToAgentNow(message, agentKey: agentKey)
            return true
        }

        app.logger.info(
            dispatched
                ? "Console connect message sent to agent"
                : "Console connect skipped: the session was superseded or closed before it was dispatched",
            metadata: [
                "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                "strato.vm.id": .string(vmId),
                "strato.agent.identity": .string(agentKey),
                "stream": .string(stream.protocolValue),
            ])
        return dispatched
    }

    /// Send console disconnect message to agent
    func sendConsoleDisconnect(sessionId: String) async throws {
        let sessionInfo: ConsoleSessionInfo? = lock.withLock {
            sessions[sessionId]
        }

        guard let session = sessionInfo else {
            // Session already removed, nothing to do
            return
        }

        let message = ConsoleDisconnectMessage(
            vmId: session.vmId,
            sessionId: sessionId
        )

        try await sendMessageToAgent(message, agentKey: session.agentKey)
    }

    // MARK: - Private Helpers

    private func sendMessageToAgent<T: WebSocketMessage>(_ message: T, agentKey: String) async throws {
        try sendMessageToAgentNow(message, agentKey: agentKey)
    }

    /// Enqueue on the agent socket without suspending, so a caller holding
    /// `lock` fixes the order of its message relative to other sends.
    private func sendMessageToAgentNow<T: WebSocketMessage>(_ message: T, agentKey: String) throws {
        app.logger.debug("Looking up WebSocket for agent", metadata: ["strato.agent.identity": .string(agentKey)])

        guard let websocket = app.websocketManager.getConnection(agentKey: agentKey) else {
            app.logger.error("Agent WebSocket not found", metadata: ["strato.agent.identity": .string(agentKey)])
            throw ConsoleSessionError.agentNotConnected(agentKey)
        }

        let data = try WireProtocol.encodeEnvelope(message)

        app.logger.debug(
            "Sending message to agent",
            metadata: [
                "strato.agent.identity": .string(agentKey),
                "messageType": .string(message.type.rawValue),
                "dataSize": .stringConvertible(data.count),
            ])

        websocket.send(data)
    }
}

// MARK: - Errors

enum ConsoleSessionError: Error, LocalizedError {
    case sessionNotFound(String)
    case agentNotConnected(String)
    case sessionExpired(String)
    case sessionMismatch(String)
    case alreadyAttached(String)
    case capacityExceeded

    var errorDescription: String? {
        switch self {
        case .capacityExceeded:
            return "This control-plane replica has reached its interactive session limit; try again shortly"
        case .sessionNotFound(let sessionId):
            return "Console session not found: \(sessionId)"
        case .agentNotConnected(let agentKey):
            return "Agent not connected: \(agentKey)"
        case .sessionExpired(let sessionId):
            return "Console session expired: \(sessionId)"
        case .sessionMismatch(let sessionId):
            return "Console session does not belong to this VM and user: \(sessionId)"
        case .alreadyAttached(let sessionId):
            return "Console session is already attached: \(sessionId)"
        }
    }
}

// MARK: - Application Extension

extension Application {
    private struct ConsoleSessionManagerKey: StorageKey, LockKey {
        typealias Value = ConsoleSessionManager
    }

    var consoleSessionManager: ConsoleSessionManager {
        get {
            lazyService(ConsoleSessionManagerKey.self) { ConsoleSessionManager(app: self) }
        }
    }
}

extension Request {
    var consoleSessionManager: ConsoleSessionManager {
        return application.consoleSessionManager
    }
}
