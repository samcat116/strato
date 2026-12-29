import Foundation
import NIOConcurrencyHelpers
import SQLKit
import StratoShared
import Vapor

/// Manages guest exec sessions between browser WebSockets and agents, closely
/// modeled on `ConsoleSessionManager`.
///
/// A session has two phases:
/// 1. **Pending** — minted by `POST /api/{vms|sandboxes}/:id/exec`. Records who
///    may attach (the creating user), which resource/agent the exec targets,
///    and the exec request itself. Expires after `pendingSessionTTL` if never
///    attached; expired entries are swept lazily on access.
/// 2. **Attached** — the browser connected to the resource's exec attach route
///    and the `GuestExecStartMessage` went to the agent. Frames are relayed both
///    ways until exit/close.
///
/// The mint, the attach and the agent's socket may each be on a different
/// control-plane replica (STR-316). A minted session is shared through the
/// coordination store until it is claimed by an attach, and `AgentSessionRelay`
/// carries the frames when another replica holds the agent's socket. The
/// attached session itself lives only on the replica with the browser.
///
/// This is NOT an actor to avoid event loop conflicts with NIO WebSockets.
/// Safety: `app` is immutable and every access to pending, attached, and browser
/// state is inside `lock`. Returned session values are
/// immutable snapshots rather than references to that state.
final class GuestExecSessionManager: @unchecked Sendable {
    /// How long a pending session may sit unattached before it expires.
    static let pendingSessionTTL: TimeInterval = 60

    private let lock = NIOLock()
    private let app: Application

    /// Sessions minted by the exec endpoint, awaiting a browser attach.
    private var pendingSessions: [String: PendingExecSession] = [:]

    /// Maps sessionId -> attached session info.
    private var sessions: [String: AttachedExecSession] = [:]

    /// Maps sessionId -> browser WebSocket.
    private var frontends: [String: Frontend] = [:]
    /// Maps sessionId -> bounded, ordered output toward the browser (STR-330).
    private var outputs: [String: BoundedBrowserOutput] = [:]
    /// Maps sessionId -> this session's slot under the replica-wide ceiling.
    private var leases: [String: InteractiveSessionLease] = [:]
    private var terminationHandlers: [String: @Sendable (String) -> Void] = [:]
    private var terminationReasons: [String: String] = [:]

    /// A minted-but-not-yet-attached exec session: everything needed to build
    /// the `GuestExecStartMessage` once the browser attaches.
    struct PendingExecSession: Codable, Sendable {
        let sessionId: String
        /// The protobuf enum is not Codable, so the shared copy holds its raw value.
        private let resourceKindValue: Int
        var resourceKind: GuestResourceKind { GuestResourceKind(rawValue: resourceKindValue) ?? .unspecified }
        let resourceId: String
        let agentKey: String
        /// The person or machine that asked for the session. Only they may attach.
        let ownerID: UUID
        let command: [String]
        let env: [String: String]?
        let workingDir: String?
        let tty: Bool
        let rows: Int?
        let cols: Int?
        let outputMode: GuestExecOutputMode
        /// Immutable attribution retained until every asynchronous lifecycle
        /// fact has been emitted.
        let auditContext: GuestExecutionAuditContext?
        let createdAt: Date
        let expiresAt: Date
        /// Whether the coordination store holds this session too, so that any
        /// replica can attach it. PostgreSQL decides which one does: see
        /// `GuestExecWebSocketController`.
        var isShared = false

        /// `ownerID` keeps the name it is stored under, so that replicas of two
        /// releases can hand a session over during an upgrade.
        private enum CodingKeys: String, CodingKey {
            case sessionId, resourceKindValue, resourceId, agentKey, command, env, workingDir, tty, rows, cols
            case outputMode, auditContext, createdAt, expiresAt, isShared
            case ownerID = "userId"
        }

        init(
            sessionId: String, resourceKind: GuestResourceKind, resourceId: String, agentKey: String, ownerID: UUID,
            command: [String], env: [String: String]?, workingDir: String?, tty: Bool, rows: Int?, cols: Int?,
            outputMode: GuestExecOutputMode, auditContext: GuestExecutionAuditContext?, createdAt: Date,
            expiresAt: Date
        ) {
            self.sessionId = sessionId
            self.resourceKindValue = resourceKind.rawValue
            self.resourceId = resourceId
            self.agentKey = agentKey
            self.ownerID = ownerID
            self.command = command
            self.env = env
            self.workingDir = workingDir
            self.tty = tty
            self.rows = rows
            self.cols = cols
            self.outputMode = outputMode
            self.auditContext = auditContext
            self.createdAt = createdAt
            self.expiresAt = expiresAt
        }
    }

    struct AttachedExecSession: Sendable {
        let sessionId: String
        let resourceKind: GuestResourceKind
        let resourceId: String
        let agentKey: String
        let ownerID: UUID
        let outputMode: GuestExecOutputMode
        let auditContext: GuestExecutionAuditContext?
        var agentConfirmedStarted: Bool
        var agentConfirmedStartedAt: Date?
        let attachedAt: Date
        var lastActivityAt: Date
        /// Set when what the command reads and prints is recorded.
        let recording: SandboxExecRecording?
        /// Set once the control plane told the agent to stop the command and
        /// waits to hear that it did.
        var stop: Stop?
    }

    struct Stop: Sendable {
        let outcome: GuestExecutionAudit.ExecEndOutcome
        let reason: String
    }

    init(app: Application) {
        self.app = app
    }

    // MARK: - Pending sessions

    /// Mint a pending session for a validated exec request. Returns the
    /// session (including `expiresAt`) for the 201 response.
    func createPendingSession(
        sessionId: String = UUID().uuidString,
        resourceKind: GuestResourceKind,
        resourceId: String,
        agentKey: String,
        ownerID: UUID,
        command: [String],
        env: [String: String]?,
        workingDir: String?,
        tty: Bool,
        rows: Int?,
        cols: Int?,
        outputMode: GuestExecOutputMode = .raw,
        auditContext: GuestExecutionAuditContext? = nil,
        now: Date = Date()
    ) -> PendingExecSession {
        let session = PendingExecSession(
            sessionId: sessionId,
            resourceKind: resourceKind,
            resourceId: resourceId,
            agentKey: agentKey,
            ownerID: ownerID,
            command: command,
            env: env,
            workingDir: workingDir,
            tty: tty,
            rows: rows,
            cols: cols,
            outputMode: outputMode,
            auditContext: auditContext,
            createdAt: now,
            expiresAt: now.addingTimeInterval(Self.pendingSessionTTL)
        )

        lock.withLock {
            sweepExpiredPendingLocked(now: now)
            pendingSessions[session.sessionId] = session
        }

        app.logger.info(
            "Guest exec session created",
            metadata: [
                "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(session.sessionId),
                "resourceKind": .string(resourceKind.protocolValue),
                LogMetadata.guestResourceIDKey(for: resourceKind): .string(resourceId),
                "strato.agent.identity": .string(agentKey),
            ])

        return session
    }

    /// Whether a pending (unexpired, unattached) session exists.
    func hasPendingSession(sessionId: String, now: Date = Date()) -> Bool {
        lock.withLock {
            sweepExpiredPendingLocked(now: now)
            return pendingSessions[sessionId] != nil
        }
    }

    /// Make a minted session attachable on every replica. Without the
    /// coordination store it stays attachable on this one.
    func sharePendingSession(_ session: PendingExecSession) async {
        var shared = session
        shared.isShared = true
        guard let data = try? JSONEncoder().encode(shared) else { return }
        let stored = await app.coordination.sharePendingSession(
            session.sessionId, value: String(decoding: data, as: UTF8.self),
            ttlSeconds: Int(Self.pendingSessionTTL))
        guard stored else { return }
        lock.withLock { pendingSessions[session.sessionId]?.isShared = true }
    }

    /// Learn about a session that another replica minted.
    func adoptPendingSession(sessionId: String) async {
        let known = lock.withLock { pendingSessions[sessionId] != nil || sessions[sessionId] != nil }
        guard !known, let stored = try? await app.coordination.pendingSession(sessionId),
            let session = try? JSONDecoder().decode(PendingExecSession.self, from: Data(stored.utf8)),
            session.sessionId == sessionId
        else { return }
        lock.withLock {
            guard sessions[sessionId] == nil else { return }
            pendingSessions[sessionId] = session
        }
    }

    /// Stop offering an attached session to the other replicas. A copy that
    /// stays behind expires; PostgreSQL refuses to attach it a second time.
    func unsharePendingSession(_ session: PendingExecSession) async {
        guard session.isShared else { return }
        await app.coordination.removePendingSession(session.sessionId)
    }

    /// Check that a session can be attached, without consuming it.
    /// `attachSession` repeats this after the caller's own admission steps.
    func validatePendingSession(
        sessionId: String, resourceKind: GuestResourceKind, resourceId: String, ownerID: UUID, now: Date = Date()
    ) throws {
        _ = try lock.withLock {
            try attachablePendingLocked(
                sessionId: sessionId, resourceKind: resourceKind, resourceId: resourceId, ownerID: ownerID, now: now)
        }
    }

    /// Must be called while holding `lock`.
    private func attachablePendingLocked(
        sessionId: String, resourceKind: GuestResourceKind, resourceId: String, ownerID: UUID, now: Date
    ) throws -> PendingExecSession {
        if sessions[sessionId] != nil {
            throw GuestExecSessionError.alreadyAttached(sessionId)
        }
        guard let pending = pendingSessions[sessionId] else {
            sweepExpiredPendingLocked(now: now)
            throw GuestExecSessionError.sessionNotFound(sessionId)
        }
        guard pending.expiresAt > now else {
            pendingSessions.removeValue(forKey: sessionId)
            throw GuestExecSessionError.sessionExpired(sessionId)
        }
        // Compare as UUIDs so casing differences cannot cause a false
        // mismatch between the minted id and the path parameter.
        let resourceMatches =
            pending.resourceKind == resourceKind
            && UUID(uuidString: pending.resourceId) == UUID(uuidString: resourceId)
        let ownerMatches = pending.ownerID == ownerID
        guard resourceMatches, ownerMatches else {
            throw GuestExecSessionError.sessionMismatch(sessionId)
        }
        return pending
    }

    // MARK: - Attach

    /// Consume a pending session and bind the browser WebSocket to it.
    ///
    /// Validates that the session exists, has not expired, targets the supplied
    /// resource, and was minted for `ownerID`. On success the session moves from
    /// pending to attached and the returned value carries the exec request for
    /// `sendExecStart(for:)`.
    ///
    /// `capture` takes the place of a browser for `run`. Unit tests pass neither
    /// to exercise the lifecycle without a live socket. `request` is the one that
    /// attaches; without it the minting request keeps the attribution.
    func attachSession(
        sessionId: String,
        resourceKind: GuestResourceKind,
        resourceId: String,
        ownerID: UUID,
        websocket: WebSocket?,
        capture: GuestExecCapture? = nil,
        outputSink: (any BrowserFrameSink)? = nil,
        request: Request? = nil,
        reservedLease: InteractiveSessionLease? = nil,
        now: Date = Date()
    ) throws -> PendingExecSession {
        // Checked before consuming the pending session, so a refused attach
        // can be retried within the pending TTL. A caller with its own
        // one-shot admission to consume first reserves the slot up front; see
        // `reserveExecCapacity`.
        let lease = try reservedLease ?? reserveExecCapacity()
        let output = (outputSink ?? websocket.map { WebSocketFrameSink(websocket: $0) }).map { sink in
            BoundedBrowserOutput(sink: sink, admission: app.interactiveSessionAdmission) {
                [weak self] failure in
                self?.abortOutput(sessionId: sessionId, failure: failure)
            }
        }
        let session: PendingExecSession
        do {
            session = try attachSessionLocked(
                sessionId: sessionId, resourceKind: resourceKind, resourceId: resourceId, ownerID: ownerID,
                frontend: capture.map(Frontend.capture) ?? websocket.map(Frontend.browser), output: output,
                request: request, lease: lease, now: now)
        } catch {
            lease.release()
            throw error
        }

        app.logger.info(
            "Guest exec session attached",
            metadata: [
                "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                "resourceKind": .string(session.resourceKind.protocolValue),
                LogMetadata.guestResourceIDKey(for: session.resourceKind): .string(
                    session.resourceId),
                "strato.agent.identity": .string(session.agentKey),
            ])

        return session
    }

    /// Reserve a replica session slot for an exec attach that has its own
    /// one-shot admission to consume before `attachSession`.
    ///
    /// A sandbox attach consumes its durable activity lease before attaching,
    /// and a consumed lease cannot be activated again. Refusing on capacity
    /// after that would make the advertised retry impossible, so the slot is
    /// reserved first and handed to `attachSession(reservedLease:)`. Release
    /// it if the attach is abandoned; releasing is idempotent.
    func reserveExecCapacity() throws -> InteractiveSessionLease {
        guard let lease = app.interactiveSessionAdmission.admit(.exec) else {
            throw GuestExecSessionError.capacityExceeded
        }
        return lease
    }

    private func attachSessionLocked(
        sessionId: String,
        resourceKind: GuestResourceKind,
        resourceId: String,
        ownerID: UUID,
        frontend: Frontend?,
        output: BoundedBrowserOutput?,
        request: Request?,
        lease: InteractiveSessionLease,
        now: Date
    ) throws -> PendingExecSession {
        try lock.withLock { () -> PendingExecSession in
            let pending = try attachablePendingLocked(
                sessionId: sessionId, resourceKind: resourceKind, resourceId: resourceId, ownerID: ownerID, now: now)
            pendingSessions.removeValue(forKey: sessionId)
            sessions[sessionId] = AttachedExecSession(
                sessionId: sessionId,
                resourceKind: pending.resourceKind,
                resourceId: pending.resourceId,
                agentKey: pending.agentKey,
                ownerID: pending.ownerID,
                outputMode: pending.outputMode,
                auditContext: request.flatMap { pending.auditContext?.attached(by: $0) } ?? pending.auditContext,
                agentConfirmedStarted: false,
                agentConfirmedStartedAt: nil,
                attachedAt: now,
                lastActivityAt: now,
                recording: pending.resourceKind == .sandbox && !pending.tty
                    ? app.recordSandboxExec(
                        sandboxID: pending.resourceId, sessionID: sessionId, agentKey: pending.agentKey)
                    : nil
            )
            frontends[sessionId] = frontend
            if let output {
                outputs[sessionId] = output
            }
            leases[sessionId] = lease
            return pending
        }
    }

    /// A session's browser output overflowed or a write failed (STR-330).
    ///
    /// Termination rides the controller's serial pump, like every other
    /// control-plane-owned end: it tells the agent to close the exec, records
    /// the end, and closes the socket. The socket is also armed to drop a peer
    /// that never answers the close, because the pump's own final frame would
    /// otherwise wait forever behind the stalled output.
    func abortOutput(sessionId: String, failure: BoundedBrowserOutput.Failure) {
        let frontend = lock.withLock { frontends[sessionId] }
        Telemetry.interactiveOutputAborted(kind: InteractiveSessionKind.exec.rawValue, reason: failure.telemetryReason)
        app.logger.warning(
            "Closing guest exec session: browser output \(failure.telemetryReason)",
            metadata: [
                "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
            ])
        requestTermination(sessionId: sessionId, reason: failure.userMessage)
        if case .browser(let websocket) = frontend { websocket.pingInterval = WebSocket.stalledCloseGrace }
    }

    // MARK: - Session lifecycle

    /// End an attached session from a control-plane-owned terminal path (start
    /// delivery failure or browser/operator termination). The locked removal is
    /// the idempotency claim: whichever terminal path takes the session first is
    /// the only one allowed to append `vm.exec.ended`.
    func endSession(
        sessionId: String,
        outcome: GuestExecutionAudit.ExecEndOutcome,
        exitCode: Int? = nil,
        reason: String? = nil,
        timestamp: Date? = nil
    ) async {
        guard let removed = removeSession(sessionId: sessionId, timestamp: timestamp) else { return }
        await recordEnded(
            removed,
            outcome: outcome,
            exitCode: exitCode,
            reason: reason)
    }

    /// Installed by the controller's serial pump, so termination can never
    /// overtake a start that is currently awaiting agent delivery.
    func setTerminationHandler(sessionId: String, handler: @escaping @Sendable (String) -> Void) {
        let reason = lock.withLock { () -> String? in
            guard sessions[sessionId] != nil else { return nil }
            terminationHandlers[sessionId] = handler
            return terminationReasons[sessionId]
        }
        if let reason { handler(reason) }
    }

    func requestTermination(sessionId: String, reason: String, idleAt: Date? = nil) {
        let handler = lock.withLock { () -> (@Sendable (String) -> Void)? in
            guard sessions[sessionId] != nil, terminationReasons[sessionId] == nil else { return nil }
            if let idleAt, let session = sessions[sessionId],
                idleAt.timeIntervalSince(session.lastActivityAt) < Double(GuestExecLimits.idleTimeoutSeconds)
            {
                return nil
            }
            terminationReasons[sessionId] = reason
            return terminationHandlers[sessionId]
        }
        handler?(reason)
    }

    func noteActivity(sessionId: String, now: Date = Date()) {
        lock.withLock {
            guard var session = sessions[sessionId], terminationReasons[sessionId] == nil else { return }
            session.lastActivityAt = now
            sessions[sessionId] = session
        }
    }

    /// Every replica maintains its own sockets; PostgreSQL carries requests
    /// from any API replica to the socket owner without a Valkey dependency.
    func maintainSessions(now: Date = Date()) async {
        await app.agentSessionRelay.maintain()
        let attached = lock.withLock {
            sweepExpiredPendingLocked(now: now)
            return sessions.values.filter { terminationReasons[$0.sessionId] == nil }
        }
        var leases: [(renewal: VMExecSessionLimits.Renewal, sessionID: String)] = []
        for session in attached where session.resourceKind == .virtualMachine {
            guard let id = UUID(uuidString: session.sessionId),
                let vmID = UUID(uuidString: session.resourceId)
            else { continue }
            if now.timeIntervalSince(session.lastActivityAt) >= Double(GuestExecLimits.idleTimeoutSeconds) {
                requestTermination(sessionId: session.sessionId, reason: "Exec session idle timeout", idleAt: now)
                continue
            }
            leases.append(
                (
                    .init(id: id, vmID: vmID, ownerID: session.ownerID, lastActivity: session.lastActivityAt),
                    session.sessionId
                ))
        }
        guard !leases.isEmpty else { return }
        do {
            guard let sql = app.db as? any SQLDatabase else { throw Abort(.internalServerError) }
            let renewed = try await VMExecSessionLimits.renew(leases.map(\.renewal), on: sql)
            for lease in leases where !renewed.contains(lease.renewal.id) {
                requestTermination(
                    sessionId: lease.sessionID, reason: "Exec session terminated or presence lease expired")
            }
        } catch {
            // Losing presence authority still fails closed, including a failed
            // batch after an earlier batch succeeded.
            app.logger.warning("Could not renew VM exec presence: \(error)")
            for lease in leases {
                requestTermination(sessionId: lease.sessionID, reason: "Exec session presence unavailable")
            }
        }
    }

    /// Get attached session info.
    func getSession(sessionId: String) -> AttachedExecSession? {
        lock.withLock {
            sessions[sessionId]
        }
    }

    /// Tear down every session targeting `agentKey` because its socket is
    /// gone (crash, network drop, or graceful unregister). Each attached
    /// browser gets a terminal error frame and a close — instead of a
    /// silently frozen terminal — and pending sessions that could never
    /// start are dropped.
    ///
    /// Sessions relayed to another replica stay by default: that replica holds
    /// a socket of its own for this agent, and says so when it loses it. An
    /// agent that moved there may still be closing its old socket here.
    func closeAllSessions(
        forAgent agentKey: String,
        reason: String,
        includingRelayed: Bool = false,
        timestamp: Date? = nil
    ) async {
        let relay = app.agentSessionRelay
        let (closed, pendingVMIds): ([RemovedExecSession], [UUID]) = lock.withLock {
            let pending = pendingSessions.values.filter { $0.agentKey == agentKey && !$0.isShared }
            let pendingSessionIds = pending.map(\.sessionId)
            let pendingVMIds = pending.filter { $0.resourceKind == .virtualMachine }
                .compactMap { UUID(uuidString: $0.sessionId) }
            for sessionId in pendingSessionIds {
                pendingSessions.removeValue(forKey: sessionId)
            }
            var closed: [RemovedExecSession] = []
            let attachedSessionIds = sessions.values
                .filter { $0.agentKey == agentKey }
                .map(\.sessionId)
                .filter { includingRelayed || !relay.isRemote($0) }
            for sessionId in attachedSessionIds {
                if let removed = removeSessionLocked(
                    sessionId: sessionId, timestamp: timestamp)
                {
                    closed.append(removed)
                }
            }
            return (closed, pendingVMIds)
        }

        await closeDisconnected(closed, reason: reason)
        // Pending tokens never reached the lifecycle audit path, but their
        // admission leases must be released on an explicit disconnect too.
        for id in pendingVMIds {
            do { try await VMExecSessionLimits.remove(id: id, on: app.db) } catch {
                app.logger.warning("Could not remove pending VM exec presence: \(error)")
            }
        }
    }

    /// Tell browsers that their agent is gone, then record it. This is not
    /// evidence that a guest process ended, so no sandbox activity is released.
    private func closeDisconnected(_ closed: [RemovedExecSession], reason: String) async {
        // User-facing teardown is independent of audit availability. Close every
        // browser first, then enqueue the append-only facts after the lock and
        // session side effects are complete.
        for removed in closed {
            app.logger.info(
                "Closed guest exec session: agent disconnected",
                metadata: [
                    "strato.session.kind": .string("guest_exec"),
                    "strato.session.id": .string(removed.session.sessionId),
                    "strato.agent.identity": .string(removed.session.agentKey),
                ])
            removed.frontend?.failed(reason: reason, agentSaysSo: false)
        }
        for removed in closed {
            await recordEnded(removed, outcome: .disconnected, reason: reason)
        }
    }

    // MARK: - Browser → agent

    /// Send the exec start message to the agent for a freshly attached session.
    func sendExecStart(
        for session: PendingExecSession, outputLimit: Int? = nil, stopAfter: Duration? = nil
    ) async throws {
        let message = GuestExecStartMessage(
            resourceKind: session.resourceKind,
            resourceId: session.resourceId,
            sessionKind: .interactive,
            sessionId: session.sessionId,
            command: session.command,
            env: session.env,
            workingDir: session.workingDir,
            tty: session.tty,
            rows: session.rows,
            cols: session.cols
        )
        do {
            try await app.agentSessionRelay.open(
                sessionID: session.sessionId, kind: .guestExec, agentKey: session.agentKey,
                first: MessageEnvelope(message: message),
                abandon: MessageEnvelope(
                    message: GuestExecCloseMessage(
                        sessionId: session.sessionId,
                        reason: stopAfter == nil ? "client connection lost" : "command timed out or lost its client")),
                outputLimit: outputLimit, stopAfter: stopAfter)
        } catch {
            if AgentSessionRelay.neverReachedAgent(error) {
                await releaseSandboxActivity(sessionId: session.sessionId, agentKey: session.agentKey)
            }
            throw error
        }
    }

    /// End a session whose start message could not be sent, or whose delivery
    /// was not confirmed. In that case the command may have run.
    func startFailed(sessionId: String, _ error: any Error) async {
        await endSession(
            sessionId: sessionId,
            outcome: AgentSessionRelay.neverReachedAgent(error) ? .refused : .disconnected,
            reason: "Could not dispatch exec start: \(error.localizedDescription)")
    }

    // MARK: - Run to completion

    struct RunResult: Sendable {
        let output: GuestExecOutputBuffer
        /// Nil when the command was stopped at its timeout.
        let exitCode: Int?
    }

    enum RunError: Error {
        /// The agent didn't get the command, or answered that it didn't start.
        case notStarted(reason: String)
        /// The command may have run, and how it ended is unknown.
        case interrupted(reason: String)
    }

    /// How long a run that timed out waits for the agent to say that the
    /// command is gone.
    static let runStopGrace: Duration = .seconds(5)

    /// Run a minted sandbox session to its end and return what it printed
    /// (STR-315). The command gets no input: its stdin is closed at once.
    ///
    /// Runs in a task of its own, so that cancelling the caller doesn't stop
    /// the command.
    func run(_ pending: PendingExecSession, timeout: Duration, outputLimit: Int) async throws -> RunResult {
        try await Task { try await runToEnd(pending, timeout: timeout, outputLimit: outputLimit) }.value
    }

    private func runToEnd(
        _ pending: PendingExecSession, timeout: Duration, outputLimit: Int
    ) async throws -> RunResult {
        guard let sandboxID = UUID(uuidString: pending.resourceId), let leaseID = UUID(uuidString: pending.sessionId)
        else { throw GuestExecSessionError.sessionNotFound(pending.sessionId) }
        let sessionId = pending.sessionId
        let capture = GuestExecCapture(outputLimit: outputLimit)

        do {
            let slot = try reserveExecCapacity()
            do {
                try await SandboxActivityService.activate(id: sandboxID, sessionID: leaseID, on: app.db)
                _ = try attachSession(
                    sessionId: sessionId, resourceKind: pending.resourceKind, resourceId: pending.resourceId,
                    ownerID: pending.ownerID, websocket: nil, capture: capture, reservedLease: slot)
            } catch {
                slot.release()
                throw error
            }
        } catch {
            // Nobody can retry this session, so it must not keep the sandbox busy.
            try? await SandboxActivityService.end(id: sandboxID, sessionID: leaseID, on: app.db)
            if let context = pending.auditContext {
                await app.audit.recordFailOpen(
                    GuestExecutionAudit.makeExecEndedRecord(
                        context, outcome: .refused, reason: error.localizedDescription))
            }
            throw error
        }

        // The time it takes to reach the agent counts too.
        let deadline = Task {
            try await Task.sleep(for: timeout)
            capture.stopIsDue()
        }
        defer { deadline.cancel() }

        // Another replica can take seconds to confirm the start. The command may
        // run by then, so its time limit doesn't wait for that.
        let start = Task { () -> (any Error)? in
            do {
                // The stop below is normally there a second earlier.
                try await sendExecStart(
                    for: pending, outputLimit: outputLimit, stopAfter: timeout + .seconds(1))
                return nil
            } catch {
                capture.finish(.startFailed(error))
                return error
            }
        }

        var stop = Stop(outcome: .timedOut, reason: "command timed out")
        var inputFailure: String?
        var started = false
        var stopping = false
        var grace: Task<Void, any Error>?
        defer { grace?.cancel() }
        for await event in capture.events {
            switch event {
            case .startFailed(let error):
                await startFailed(sessionId: sessionId, error)
                throw AgentSessionRelay.neverReachedAgent(error)
                    ? RunError.notStarted(reason: error.localizedDescription)
                    : RunError.interrupted(reason: error.localizedDescription)
            case .started:
                started = true
                guard !stopping else { continue }
                // Delivery can take seconds, which must not hold up the timeout.
                Task {
                    do {
                        try await routeInput(sessionId: sessionId, data: nil, eof: true)
                    } catch {
                        capture.inputFailed()
                    }
                }
            case .inputFailed:
                guard !stopping else { continue }
                // The command may wait for the end of its input, so it is
                // stopped now and not when its time is up. If it ended before
                // the input came, its exit code is on the way.
                let failure = "the end of its input could not be delivered"
                inputFailure = failure
                stop = Stop(outcome: .terminated, reason: failure)
                capture.stopIsDue()
            case .exited(let code):
                // Also when it was told to stop: it had ended by itself before
                // the agent got to that.
                return RunResult(output: capture.output, exitCode: code)
            case .closed(let reason):
                if let inputFailure { throw RunError.interrupted(reason: inputFailure) }
                if stopping { return RunResult(output: capture.output, exitCode: nil) }
                throw started ? RunError.interrupted(reason: reason) : RunError.notStarted(reason: reason)
            case .lost(let reason):
                // If the start fails, `sendExecStart` still frees the sandbox in
                // the database, which must not happen after the answer.
                if let error = await start.value, AgentSessionRelay.neverReachedAgent(error) {
                    throw RunError.notStarted(reason: error.localizedDescription)
                }
                if stopping, started, inputFailure == nil { return RunResult(output: capture.output, exitCode: nil) }
                throw RunError.interrupted(reason: reason)
            case .stopDue:
                guard !stopping else { continue }
                stopping = true
                // An agent that is still starting the command handles this
                // after the start, so only its answer proves that nothing runs.
                requestExecStop(sessionId: sessionId, stop)
                grace = Task {
                    try await Task.sleep(for: Self.runStopGrace)
                    // Whether the command can have run depends on the start.
                    _ = await start.value
                    capture.stopWaiting()
                }
            }
        }
        // Once more, because the first try may be lost. The caller has waited
        // long enough, so this doesn't wait for another replica to confirm it.
        let close = GuestExecCloseMessage(sessionId: sessionId, reason: stop.reason)
        if app.agentSessionRelay.isRemote(sessionId) {
            app.agentSessionRelay.endWithoutWaiting(sessionID: sessionId, close)
        } else if let session = getSession(sessionId: sessionId) {
            try? await sendMessageToAgent(close, session: session)
        }
        await endSession(sessionId: sessionId, outcome: stop.outcome, reason: stop.reason)
        if let inputFailure { throw RunError.interrupted(reason: inputFailure) }
        guard started else {
            throw RunError.interrupted(reason: "it had not started when its time was up, and may still start briefly")
        }
        return RunResult(output: capture.output, exitCode: nil)
    }

    /// Tell the agent to stop a command, and keep the session for its answer.
    /// Doesn't wait for the delivery, which must not hold up the caller's grace.
    /// Another replica may not get it, or get it before the start. Then it stops
    /// the command itself: see `stopAfter` in `AgentSessionRelay.open`.
    private func requestExecStop(sessionId: String, _ stop: Stop) {
        let session = lock.withLock { () -> AttachedExecSession? in
            sessions[sessionId]?.stop = stop
            return sessions[sessionId]
        }
        // Without a session its ending is already among the events.
        guard let session else { return }
        Task {
            try? await sendMessageToAgent(
                GuestExecCloseMessage(sessionId: sessionId, reason: stop.reason), session: session)
        }
    }

    /// Relay browser stdin bytes (and/or EOF) to the agent.
    func routeInput(sessionId: String, data: Data?, eof: Bool = false) async throws {
        guard let session = getSession(sessionId: sessionId) else {
            throw GuestExecSessionError.sessionNotFound(sessionId)
        }
        if let data { session.recording?.append(data, stream: "stdin") }
        let message: GuestExecInputMessage
        if let data {
            message = GuestExecInputMessage(sessionId: sessionId, rawData: data, eof: eof)
        } else {
            message = GuestExecInputMessage(sessionId: sessionId, eof: eof)
        }
        try await sendMessageToAgent(message, session: session)
    }

    /// Relay a browser resize request to the agent.
    func routeResize(sessionId: String, rows: Int, cols: Int) async throws {
        guard let session = getSession(sessionId: sessionId) else {
            throw GuestExecSessionError.sessionNotFound(sessionId)
        }
        let message = GuestExecResizeMessage(sessionId: sessionId, rows: rows, cols: cols)
        try await sendMessageToAgent(message, session: session)
    }

    /// Tell the agent to tear down the exec session (browser disconnected).
    /// A no-op when the session is already gone (e.g. removed after exit).
    func sendExecClose(sessionId: String, reason: String? = nil) async throws {
        guard let session = getSession(sessionId: sessionId) else { return }
        let message = GuestExecCloseMessage(sessionId: sessionId, reason: reason)
        if app.agentSessionRelay.isRemote(sessionId) {
            try await app.agentSessionRelay.end(sessionID: sessionId, MessageEnvelope(message: message))
        } else {
            try await sendMessageToAgent(message, session: session)
        }
    }

    // MARK: - Agent → browser

    /// Handle one `guest_exec_*` message from an agent whose socket is here.
    ///
    /// What the message proves about the guest is stored first, by the replica
    /// that heard it. Then the replica with the browser gets the message, which
    /// is this one unless `AgentSessionRelay` holds the session for another.
    func handleAgentMessage(
        _ envelope: MessageEnvelope, fromAgentKey agentKey: String, timestamp: Date? = nil
    ) async throws {
        let relay = app.agentSessionRelay
        switch envelope.type {
        case .guestExecStarted:
            let message = try envelope.decode(as: GuestExecStartedMessage.self)
            await noteSandboxStarted(sessionId: message.sessionID, agentKey: agentKey)
            if !relay.forward(sessionID: message.sessionID, agentKey: agentKey, envelope) {
                await deliverStarted(sessionId: message.sessionID, fromAgentKey: agentKey, timestamp: timestamp)
            }
        case .guestExecOutput:
            let message = try envelope.decode(as: GuestExecOutputMessage.self)
            guard message.hasData else { return }
            let output = AgentSessionRelay.Output(stream: message.stream, data: message.data) {
                [sessionID = message.sessionID] stream, data in
                try MessageEnvelope(
                    message: GuestExecOutputMessage(sessionId: sessionID, stream: stream, rawData: data))
            }
            if !relay.forward(sessionID: message.sessionID, agentKey: agentKey, envelope, output: output) {
                handleOutput(
                    sessionId: message.sessionID, fromAgentKey: agentKey, stream: message.stream, data: message.data)
            }
        case .guestExecExit:
            let message = try envelope.decode(as: GuestExecExitMessage.self)
            await releaseSandboxActivity(sessionId: message.sessionID, agentKey: agentKey)
            if !relay.forward(sessionID: message.sessionID, agentKey: agentKey, envelope, isLast: true) {
                await deliverExit(
                    sessionId: message.sessionID, fromAgentKey: agentKey, exitCode: Int(message.exitCode),
                    timestamp: timestamp)
            }
        case .guestExecClosed:
            let message = try envelope.decode(as: GuestExecClosedMessage.self)
            await releaseSandboxActivity(sessionId: message.sessionID, agentKey: agentKey)
            if !relay.forward(sessionID: message.sessionID, agentKey: agentKey, envelope, isLast: true) {
                await deliverClosed(
                    sessionId: message.sessionID, fromAgentKey: agentKey, reason: message.optionalReason,
                    timestamp: timestamp)
            }
        default:
            break
        }
    }

    /// Take messages for sessions this replica opened through another one.
    func receiveRelayedSessions() {
        app.agentSessionRelay.setReceiver(.guestExec) { [weak self] sessionId, agentKey, event in
            guard let self else { return false }
            return await self.handleRelayed(event, sessionId: sessionId, agentKey: agentKey)
        }
    }

    /// Returns false when the session is gone, which stops it on the agent.
    private func handleRelayed(_ event: AgentSessionEvent, sessionId: String, agentKey: String) async -> Bool {
        guard getSession(sessionId: sessionId) != nil else { return false }
        switch event {
        case .lost(let reason):
            if case .removed(let removed) = removeSession(sessionId: sessionId, ownedBy: agentKey, timestamp: nil) {
                await closeDisconnected([removed], reason: reason)
            }
        case .envelope(let envelope):
            switch envelope.type {
            case .guestExecStarted:
                await deliverStarted(sessionId: sessionId, fromAgentKey: agentKey)
            case .guestExecOutput:
                guard let message = try? envelope.decode(as: GuestExecOutputMessage.self) else { return false }
                handleOutput(sessionId: sessionId, fromAgentKey: agentKey, stream: message.stream, data: message.data)
            case .guestExecExit:
                guard let message = try? envelope.decode(as: GuestExecExitMessage.self) else { return false }
                await deliverExit(sessionId: sessionId, fromAgentKey: agentKey, exitCode: Int(message.exitCode))
            case .guestExecClosed:
                guard let message = try? envelope.decode(as: GuestExecClosedMessage.self) else { return false }
                await deliverClosed(sessionId: sessionId, fromAgentKey: agentKey, reason: message.optionalReason)
            default:
                break
            }
        }
        return true
    }

    private func noteSandboxStarted(sessionId: String, agentKey: String) async {
        guard let id = UUID(uuidString: sessionId) else { return }
        do {
            try await SandboxActivityService.startedFromAgent(sessionID: id, agentKey: agentKey, on: app.db)
        } catch { app.logger.warning("Could not persist sandbox exec start evidence: \(error)") }
    }

    /// The exec process spawned: tell the browser it may start sending input.
    private func deliverStarted(
        sessionId: String,
        fromAgentKey agentKey: String,
        timestamp: Date? = nil
    ) async {
        let transition = claimAgentConfirmedStart(
            sessionId: sessionId, fromAgentKey: agentKey, timestamp: timestamp)
        switch transition {
        case .started(let session, let frontend):
            if let context = session.auditContext,
                let startedAt = session.agentConfirmedStartedAt
            {
                let auditRecord = GuestExecutionAudit.makeExecStartedRecord(
                    context,
                    timestamp: startedAt)
                await app.audit.recordFailOpen(auditRecord)
            }
            frontend?.started()
        case .duplicate:
            app.logger.debug(
                "Ignoring duplicate guest exec started event",
                metadata: [
                    "strato.session.kind": .string("guest_exec"),
                    "strato.session.id": .string(sessionId),
                    "strato.agent.identity": .string(agentKey),
                ])
        case .unknown:
            app.logger.debug(
                "Guest exec started for unknown session",
                metadata: [
                    "strato.session.kind": .string("guest_exec"),
                    "strato.session.id": .string(sessionId),
                    "strato.agent.identity": .string(agentKey),
                ])
        case .wrongAgent(let expectedAgentKey):
            logWrongAgent(
                event: "started",
                sessionId: sessionId,
                reportingAgentKey: agentKey,
                expectedAgentKey: expectedAgentKey)
        }
    }

    /// Output bytes from the exec process. Raw sessions retain the browser
    /// terminal contract; multiplexed sessions receive one stream tag byte
    /// followed by the exact agent payload.
    func handleOutput(sessionId: String, fromAgentKey agentKey: String, stream: String, data: Data) {
        let (recording, capture) = lock.withLock { () -> (SandboxExecRecording?, GuestExecCapture?) in
            guard let session = sessions[sessionId], session.agentKey == agentKey else { return (nil, nil) }
            guard case .capture(let capture) = frontends[sessionId] else { return (session.recording, nil) }
            return (session.recording, capture)
        }
        recording?.append(data, stream: stream)
        if let capture {
            capture.append(data, stream: stream)
            return
        }
        guard
            let connection = frontendConnection(
                sessionId: sessionId, fromAgentKey: agentKey, event: "output")
        else {
            // An entirely unknown session (control-plane restart, or the
            // session was already cleaned up) means the agent is streaming
            // into the void: tell it to tear down its orphaned bridge. Not
            // sent on an agent-name mismatch — a known session stays intact.
            // Replying to every such frame (rather than deduplicating) is
            // deliberate: the agent's exec close is idempotent and the burst
            // is bounded by the frames already in flight when the close
            // round-trips.
            let sessionExists = lock.withLock { sessions[sessionId] != nil }
            if !sessionExists {
                sendOrphanedBridgeClose(sessionId: sessionId, toAgentKey: agentKey)
            }
            return
        }
        switch connection.outputMode {
        case .raw:
            connection.output.send(.binary([UInt8](data)))
        case .multiplexed:
            let tag: UInt8
            switch stream {
            case "stdout": tag = 0x01
            case "stderr": tag = 0x02
            default:
                app.logger.warning(
                    "Dropping guest exec output with unknown stream",
                    metadata: [
                        "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                        "stream": .string(stream),
                    ])
                return
            }
            var frame = [UInt8]()
            frame.reserveCapacity(data.count + 1)
            frame.append(tag)
            frame.append(contentsOf: data)
            connection.output.send(.binary(frame))
        }
    }

    /// The exec process ended: report the exit code and close normally.
    private func deliverExit(
        sessionId: String,
        fromAgentKey agentKey: String,
        exitCode: Int,
        timestamp: Date? = nil
    ) async {
        switch removeSession(
            sessionId: sessionId, ownedBy: agentKey, timestamp: timestamp)
        {
        case .removed(let removed):
            removed.frontend?.exited(code: exitCode)
            await recordEnded(removed, outcome: .exited, exitCode: exitCode)
        case .unknown:
            app.logger.debug(
                "Guest exec exit for unknown session",
                metadata: [
                    "strato.session.kind": .string("guest_exec"),
                    "strato.session.id": .string(sessionId),
                    "strato.agent.identity": .string(agentKey),
                ])
        case .wrongAgent(let expectedAgentKey):
            logWrongAgent(
                event: "exit",
                sessionId: sessionId,
                reportingAgentKey: agentKey,
                expectedAgentKey: expectedAgentKey)
        }
    }

    /// The exec session ended without an exit code (spawn failure, vsock
    /// died, sandbox stopped): report the error and close.
    private func deliverClosed(
        sessionId: String,
        fromAgentKey agentKey: String,
        reason: String?,
        timestamp: Date? = nil
    ) async {
        switch removeSession(
            sessionId: sessionId, ownedBy: agentKey, timestamp: timestamp)
        {
        case .removed(let removed):
            let message = reason ?? "exec session closed by agent"
            removed.frontend?.failed(reason: message, agentSaysSo: true)
            if let stop = removed.session.stop {
                await recordEnded(removed, outcome: stop.outcome, reason: stop.reason)
                return
            }
            await recordEnded(
                removed,
                outcome: removed.session.agentConfirmedStarted ? .disconnected : .refused,
                reason: message)
        case .unknown:
            app.logger.debug(
                "Guest exec closed for unknown session",
                metadata: [
                    "strato.session.kind": .string("guest_exec"),
                    "strato.session.id": .string(sessionId),
                    "strato.agent.identity": .string(agentKey),
                ])
        case .wrongAgent(let expectedAgentKey):
            logWrongAgent(
                event: "closed",
                sessionId: sessionId,
                reportingAgentKey: agentKey,
                expectedAgentKey: expectedAgentKey)
        }
    }

    // MARK: - Private helpers

    /// Resolve the browser socket for an agent-reported event, enforcing that
    /// the reporting agent is the one the session was created against —
    /// otherwise a compromised agent could inject frames into another
    /// tenant's exec session by guessing session ids.
    private struct FrontendConnection {
        let output: BoundedBrowserOutput
        let outputMode: GuestExecOutputMode
    }

    private struct RemovedExecSession {
        let session: AttachedExecSession
        let frontend: Frontend?
        let endedAt: Date
    }

    private enum AgentConfirmedStartTransition {
        case started(AttachedExecSession, Frontend?)
        case duplicate
        case unknown
        case wrongAgent(expectedAgentKey: String)
    }

    private enum OwnedSessionRemoval {
        case removed(RemovedExecSession)
        case unknown
        case wrongAgent(expectedAgentKey: String)
    }

    private func claimAgentConfirmedStart(
        sessionId: String,
        fromAgentKey agentKey: String,
        timestamp: Date?
    ) -> AgentConfirmedStartTransition {
        lock.withLock {
            guard var session = sessions[sessionId] else { return .unknown }
            guard session.agentKey == agentKey else {
                return .wrongAgent(expectedAgentKey: session.agentKey)
            }
            guard !session.agentConfirmedStarted else { return .duplicate }
            session.agentConfirmedStarted = true
            session.agentConfirmedStartedAt = timestamp ?? Date()
            sessions[sessionId] = session
            return .started(session, frontends[sessionId])
        }
    }

    private func removeSession(
        sessionId: String,
        timestamp: Date?
    ) -> RemovedExecSession? {
        lock.withLock {
            removeSessionLocked(sessionId: sessionId, timestamp: timestamp)
        }
    }

    private func removeSession(
        sessionId: String,
        ownedBy agentKey: String,
        timestamp: Date?
    ) -> OwnedSessionRemoval {
        lock.withLock {
            guard let session = sessions[sessionId] else { return .unknown }
            guard session.agentKey == agentKey else {
                return .wrongAgent(expectedAgentKey: session.agentKey)
            }
            guard
                let removed = removeSessionLocked(
                    sessionId: sessionId, timestamp: timestamp)
            else { return .unknown }
            return .removed(removed)
        }
    }

    /// Must be called while holding `lock`.
    private func removeSessionLocked(
        sessionId: String,
        timestamp: Date?
    ) -> RemovedExecSession? {
        guard let session = sessions.removeValue(forKey: sessionId) else { return nil }
        session.recording?.finish()
        terminationHandlers.removeValue(forKey: sessionId)
        terminationReasons.removeValue(forKey: sessionId)
        let observedAt = timestamp ?? Date()
        let endedAt: Date
        if let startedAt = session.agentConfirmedStartedAt {
            endedAt = max(observedAt, startedAt.addingTimeInterval(0.000_001))
        } else {
            endedAt = observedAt
        }
        let frontend = frontends.removeValue(forKey: sessionId)
        outputs.removeValue(forKey: sessionId)?.close()
        app.agentSessionRelay.finish(sessionID: sessionId)
        leases.removeValue(forKey: sessionId)?.release()
        app.logger.info(
            "Guest exec session removed",
            metadata: [
                "strato.session.kind": .string("guest_exec"),
                "strato.session.id": .string(sessionId),
                "resourceKind": .string(session.resourceKind.protocolValue),
                LogMetadata.guestResourceIDKey(for: session.resourceKind): .string(
                    session.resourceId),
            ])
        return RemovedExecSession(session: session, frontend: frontend, endedAt: endedAt)
    }

    private func releaseSandboxActivity(sessionId: String, agentKey: String) async {
        guard let id = UUID(uuidString: sessionId), getSession(sessionId: sessionId)?.resourceKind != .virtualMachine
        else { return }
        do {
            try await SandboxActivityService.endFromAgent(sessionID: id, agentKey: agentKey, on: app.db)
        } catch {
            app.logger.warning("Could not release sandbox activity admission: \(error)")
        }
    }

    private func recordEnded(
        _ removed: RemovedExecSession,
        outcome: GuestExecutionAudit.ExecEndOutcome,
        exitCode: Int? = nil,
        reason: String? = nil
    ) async {
        // Enqueue the terminal fact before presence I/O. The browser close
        // can already be observed, so adding a database round trip before the
        // enqueue lets a consumer's audit flush miss this claimed terminal event.
        if let context = removed.session.auditContext {
            let auditRecord = GuestExecutionAudit.makeExecEndedRecord(
                context,
                outcome: outcome,
                exitCode: exitCode,
                reason: reason,
                timestamp: removed.endedAt)
            await app.audit.recordFailOpen(auditRecord)
        }
        if removed.session.resourceKind == .virtualMachine, let id = UUID(uuidString: removed.session.sessionId) {
            do { try await VMExecSessionLimits.remove(id: id, on: app.db) } catch {
                app.logger.warning("Could not release VM exec presence: \(error)")
            }
        }
    }

    private func logWrongAgent(
        event: String,
        sessionId: String,
        reportingAgentKey: String,
        expectedAgentKey: String
    ) {
        app.logger.warning(
            "Dropping guest exec \(event) from an agent that does not own the session",
            metadata: [
                "strato.session.kind": .string("guest_exec"),
                "strato.session.id": .string(sessionId),
                "strato.agent.identity": .string(reportingAgentKey),
                "strato.agent.session.identity": .string(expectedAgentKey),
            ])
    }

    private func frontendConnection(
        sessionId: String, fromAgentKey agentKey: String, event: String
    ) -> FrontendConnection? {
        let (session, output) = lock.withLock {
            (sessions[sessionId], outputs[sessionId])
        }
        guard let session else {
            app.logger.debug(
                "Guest exec \(event) for unknown session",
                metadata: [
                    "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                    "strato.agent.identity": .string(agentKey),
                ])
            return nil
        }
        guard session.agentKey == agentKey else {
            app.logger.warning(
                "Dropping guest exec \(event) from an agent that does not own the session",
                metadata: [
                    "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                    "strato.agent.identity": .string(agentKey),
                    "strato.agent.session.identity": .string(session.agentKey),
                ])
            return nil
        }
        guard let output else { return nil }
        return FrontendConnection(output: output, outputMode: session.outputMode)
    }

    /// Best-effort `GuestExecCloseMessage` to an agent that reported output
    /// for a session this control plane does not know, so the agent tears the
    /// orphaned bridge down instead of streaming forever. Errors are swallowed:
    /// this is advisory, and the agent's own sandbox-stop path also reaps
    /// bridges.
    private func sendOrphanedBridgeClose(sessionId: String, toAgentKey agentKey: String) {
        guard let websocket = app.websocketManager.getConnection(agentKey: agentKey) else { return }
        let message = GuestExecCloseMessage(sessionId: sessionId, reason: "unknown exec session")
        guard let data = try? WireProtocol.encodeEnvelope(message) else { return }
        websocket.send(data)
        app.logger.debug(
            "Sent exec close for unknown session back to reporting agent",
            metadata: [
                "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                "strato.agent.identity": .string(agentKey),
            ])
    }

    /// Must be called while holding `lock`.
    private func sweepExpiredPendingLocked(now: Date) {
        for (sessionId, pending) in pendingSessions where pending.expiresAt <= now {
            pendingSessions.removeValue(forKey: sessionId)
            app.logger.debug(
                "Expired unattached guest exec session",
                metadata: [
                    "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                    "resourceKind": .string(pending.resourceKind.protocolValue),
                    LogMetadata.guestResourceIDKey(for: pending.resourceKind): .string(
                        pending.resourceId),
                ])
        }
    }

    private func sendMessageToAgent<T: WebSocketMessage>(_ message: T, session: AttachedExecSession) async throws {
        if app.agentSessionRelay.isRemote(session.sessionId) {
            try await app.agentSessionRelay.send(
                sessionID: session.sessionId, MessageEnvelope(message: message))
            return
        }
        guard let websocket = app.websocketManager.getConnection(agentKey: session.agentKey) else {
            app.logger.error(
                "Agent WebSocket not found for guest exec message",
                metadata: ["strato.agent.identity": .string(session.agentKey)])
            throw GuestExecSessionError.agentNotConnected(session.agentKey)
        }
        websocket.send(try WireProtocol.encodeEnvelope(message))
    }
}

// MARK: - Frontends

extension GuestExecSessionManager {
    /// Who hears about a session: a browser, or a request waiting for the result.
    ///
    /// Nothing here awaits delivery. Lifecycle audit must not depend on whether a
    /// broken browser can accept its final frame.
    private enum Frontend: Sendable {
        case browser(WebSocket)
        case capture(GuestExecCapture)

        /// JSON control frame sent to the browser as a text message.
        private struct ControlFrame: Encodable {
            let type: String
            var exitCode: Int?
            var message: String?
        }

        func started() {
            switch self {
            case .browser(let websocket): Self.send(ControlFrame(type: "ready"), to: websocket)
            case .capture(let capture): capture.started()
            }
        }

        func exited(code: Int) {
            switch self {
            case .browser(let websocket):
                Self.send(ControlFrame(type: "exit", exitCode: code), to: websocket)
                Self.close(websocket)
            case .capture(let capture): capture.finish(.exited(code: code))
            }
        }

        /// `agentSaysSo` is false when the agent was lost, so the command may
        /// still run.
        func failed(reason: String, agentSaysSo: Bool) {
            switch self {
            case .browser(let websocket):
                Self.send(ControlFrame(type: "error", message: reason), to: websocket)
                Self.close(websocket)
            case .capture(let capture): capture.finish(agentSaysSo ? .closed(reason: reason) : .lost(reason: reason))
            }
        }

        private static func send(_ frame: ControlFrame, to websocket: WebSocket) {
            guard let data = try? JSONEncoder().encode(frame) else { return }
            websocket.send(String(decoding: data, as: UTF8.self))
        }

        /// The session is already gone, so a browser that stopped reading could
        /// otherwise hold this socket and its queued output budget open.
        private static func close(_ websocket: WebSocket) {
            websocket.closeAbandoningStalledPeer(code: .normalClosure)
        }
    }
}

// MARK: - Errors

enum GuestExecSessionError: Error, LocalizedError, Equatable {
    case sessionNotFound(String)
    case sessionExpired(String)
    case sessionMismatch(String)
    case alreadyAttached(String)
    case agentNotConnected(String)
    case capacityExceeded

    var errorDescription: String? {
        switch self {
        case .capacityExceeded:
            return "This control-plane replica has reached its interactive session limit; try again shortly"
        case .sessionNotFound(let sessionId):
            return "Exec session not found: \(sessionId)"
        case .sessionExpired(let sessionId):
            return "Exec session expired: \(sessionId)"
        case .sessionMismatch(let sessionId):
            return "Exec session does not match this resource or user: \(sessionId)"
        case .alreadyAttached(let sessionId):
            return "Exec session is already attached: \(sessionId)"
        case .agentNotConnected(let agentKey):
            return "Agent not connected: \(agentKey)"
        }
    }
}

// MARK: - Application Extension

extension Application {
    private struct GuestExecSessionManagerKey: StorageKey, LockKey {
        typealias Value = GuestExecSessionManager
    }

    var guestExecSessionManager: GuestExecSessionManager {
        get {
            lazyService(GuestExecSessionManagerKey.self) { GuestExecSessionManager(app: self) }
        }
    }
}

extension Request {
    var guestExecSessionManager: GuestExecSessionManager {
        return application.guestExecSessionManager
    }
}
