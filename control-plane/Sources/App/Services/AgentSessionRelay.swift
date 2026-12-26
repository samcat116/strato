import Foundation
import NIOConcurrencyHelpers
import StratoShared
import Vapor

/// Which subsystem owns a relayed session, and so who receives its messages.
enum AgentSessionKind: String, Codable, Sendable {
    case guestExec = "guest_exec"
}

/// What a session's owner hears from the replica that holds the agent socket.
enum AgentSessionEvent: Sendable {
    /// One message from the agent, in the order the agent sent it.
    case envelope(MessageEnvelope)
    /// The session is over without a word from the guest: the agent
    /// disconnected, the other replica went away, or output outran the relay.
    /// It says nothing about whether the guest process ended.
    case lost(reason: String)
}

/// Carries live agent sessions between control-plane replicas (STR-316).
///
/// A live session has a client on one replica (the *edge*) and an agent socket
/// that may be on another (the *holder*). The edge opens the session on the
/// holder and sends agent messages through it; the holder passes every message
/// the agent sends for that session back to the edge.
///
/// Streams run over `ReplicaMessageBridge.call`, which rides on Valkey pub/sub.
/// Pub/sub alone may drop or reorder, so each session has at most one batch in
/// flight per direction and sends the next only after the previous one was
/// acknowledged. That keeps order, paces a fast sender, and bounds what a
/// session can have queued in Valkey. A batch without an acknowledgement ends
/// the session: resending could repeat bytes, and skipping would lose them.
///
/// Both ends hold a lease on the session. The edge renews its leases on every
/// maintenance tick. A holder that hears nothing for `leaseDuration` tells the
/// agent to stop, and an edge that gets no answer gives up a little earlier, so
/// a crashed replica leaves neither a hung client nor an orphaned process.
///
/// Safety: all mutable state is inside `state`. `forward` is synchronous because
/// the agent's frame handler calls it for every output chunk.
final class AgentSessionRelay: Sendable {
    /// Returns false when the owner no longer knows the session.
    typealias Receiver =
        @Sendable (_ sessionID: String, _ agentKey: String, _ event: AgentSessionEvent) async -> Bool

    static let topic = "agent-session"
    /// Envelope bytes per batch. A single larger envelope still travels alone.
    static let batchBytes = 64 * 1024
    static let leaseDuration: Duration = .seconds(60)
    /// The most output that is joined into one message. As base64 in an
    /// envelope it still fits in a batch.
    static let joinedBytes = 32 * 1024
    /// Shorter than the lease, so the client is told before the agent stops.
    static let edgeGiveUp: Duration = .seconds(45)

    enum RelayError: Error, LocalizedError {
        case agentNotConnected
        case alreadyOpen
        case notOpen

        var errorDescription: String? {
            switch self {
            case .agentNotConnected: "The agent is not connected to the control plane"
            case .alreadyOpen: "The session is already open"
            case .notOpen: "The session is not open"
            }
        }
    }

    /// Whether a failed `open` proves that the agent never got the message.
    static func neverReachedAgent(_ error: any Error) -> Bool {
        if case RelayError.agentNotConnected = error { return true }
        return (error as? ReplicaMessageBridge.DeliveryError)?.isDefinitive == true
    }

    // MARK: Wire

    private enum Call: Codable {
        /// Edge to holder. `abandon` is what the holder sends the agent if it
        /// has to end the session by itself, `stopAfter` seconds.
        case open(
            sessionID: String, kind: AgentSessionKind, agentKey: String, first: Data, abandon: Data, outputLimit: Int?,
            stopAfter: Double?)
        case send(sessionID: String, envelope: Data)
        case end(sessionID: String, envelope: Data)
        case renew(sessionIDs: [String])
        /// Holder to edge.
        case deliver(
            sessionID: String, kind: AgentSessionKind, agentKey: String, envelopes: [Data], lost: String?)
    }

    private struct Reply: Codable {
        /// Whether the receiving replica knows the session.
        var known = true
        /// For `renew`: the sessions the holder does not have.
        var unknown: [String] = []
    }

    // MARK: State

    /// Output that may be joined with more of its stream while it waits.
    struct Output: Sendable {
        let stream: String
        var data: Data
        let envelope: @Sendable (_ stream: String, _ data: Data) throws -> MessageEnvelope
    }

    private enum Queued {
        case frame(Data)
        case output(Output)

        /// Bytes that each output message counts against the queue's limit in
        /// addition to its data, so that many tiny messages fill the queue too.
        static let overhead = 128

        var size: Int {
            switch self {
            case .frame(let frame): frame.count
            case .output(let output): output.data.count + Self.overhead
            }
        }

        func frame() throws -> Data {
            switch self {
            case .frame(let frame): frame
            case .output(let output): try WireProtocol.encodeEnvelope(output.envelope(output.stream, output.data))
            }
        }
    }

    private struct EdgeSession {
        let kind: AgentSessionKind
        let agentKey: String
        let holder: String
        /// False until the holder confirmed `open`; not renewed before that.
        var opened = false
        var lastConfirmed: ContinuousClock.Instant
    }

    private struct HeldSession {
        let kind: AgentSessionKind
        let agentKey: String
        let edge: String
        let abandon: Data
        let outputLimit: Int?
        /// Sends `abandon` when the session's time is up.
        let deadline: Task<Void, any Error>?
        var forwardedOutput = 0
        var lastRenewed: ContinuousClock.Instant
        var queue: [Queued] = []
        var queuedBytes = 0
        var lost: String?
        /// Nothing more is accepted; the session goes once the queue is sent.
        var finishing = false
        var draining = false

        /// Whether output can go into the message that waits last. Joining it
        /// to an earlier one would swap the order of the two streams.
        func canJoin(_ output: Output?) -> Bool {
            guard let output, case .output(let last) = queue.last, last.stream == output.stream else { return false }
            return last.data.count + output.data.count <= AgentSessionRelay.joinedBytes
        }
    }

    private struct State {
        var receivers: [AgentSessionKind: Receiver] = [:]
        var edge: [String: EdgeSession] = [:]
        var held: [String: HeldSession] = [:]
    }

    private let app: Application
    private let state = NIOLockedValueBox(State())

    init(app: Application) {
        self.app = app
    }

    /// Start answering other replicas. Called before the bridge subscribes.
    func start() async {
        await app.replicaBridge.setPeerHandler(topic: Self.topic) { [weak self] body, fromReplica in
            guard let self else { throw CancellationError() }
            let call = try JSONDecoder().decode(Call.self, from: Data(body.utf8))
            let reply = try await self.answer(call, from: fromReplica)
            return try Self.encode(reply)
        }
    }

    /// Name who receives messages for sessions of `kind` that this replica opened.
    func setReceiver(_ kind: AgentSessionKind, _ receiver: @escaping Receiver) {
        state.withLockedValue { $0.receivers[kind] = receiver }
    }

    // MARK: Edge

    /// Whether some replica holds the agent's socket.
    func canReach(agentKey: String) async -> Bool {
        if app.websocketManager.getConnection(agentKey: agentKey) != nil { return true }
        guard let holder = await app.coordination.agentRoute(agentKey: agentKey) else { return false }
        return holder != app.replicaID
    }

    /// Whether this replica opened the session on another one.
    func isRemote(_ sessionID: String) -> Bool {
        state.withLockedValue { $0.edge[sessionID] != nil }
    }

    /// Send the session's first message to the agent, wherever its socket is.
    ///
    /// When this replica holds the socket, the message goes straight out and no
    /// relay state is kept: `isRemote` is false and the agent's answers arrive
    /// here anyway.
    ///
    /// - Parameters:
    ///   - abandon: what tells the agent to stop, for when the holder has to end
    ///     the session without the edge.
    ///   - outputLimit: output bytes the client will use. The holder drops
    ///     output after the chunk that passes it, so a flood doesn't cross.
    ///   - stopAfter: when the holder sends `abandon` by itself, however slow
    ///     the way between the replicas is. The session stays open for the
    ///     agent's answer. When this replica holds the socket, stopping is up to
    ///     the caller.
    func open(
        sessionID: String, kind: AgentSessionKind, agentKey: String, first: MessageEnvelope,
        abandon: MessageEnvelope, outputLimit: Int? = nil, stopAfter: Duration? = nil
    ) async throws {
        let frame = try WireProtocol.encodeEnvelope(first)
        if let socket = app.websocketManager.getConnection(agentKey: agentKey) {
            socket.send(frame)
            return
        }
        guard let holder = await app.coordination.agentRoute(agentKey: agentKey), holder != app.replicaID else {
            throw RelayError.agentNotConnected
        }
        let abandonFrame = try WireProtocol.encodeEnvelope(abandon)
        // Registered before the call: the agent's first answer can overtake
        // the acknowledgement.
        try state.withLockedValue { state in
            guard state.edge[sessionID] == nil else { throw RelayError.alreadyOpen }
            state.edge[sessionID] = EdgeSession(kind: kind, agentKey: agentKey, holder: holder, lastConfirmed: .now)
        }
        do {
            _ = try await call(
                .open(
                    sessionID: sessionID, kind: kind, agentKey: agentKey, first: frame, abandon: abandonFrame,
                    outputLimit: outputLimit, stopAfter: stopAfter.map { $0 / .seconds(1) }),
                to: holder)
        } catch {
            state.withLockedValue { _ = $0.edge.removeValue(forKey: sessionID) }
            if !Self.neverReachedAgent(error) {
                // The agent may have started it. Stop it now if the holder can
                // hear us; its lease runs out if not.
                Task { _ = try? await call(.end(sessionID: sessionID, envelope: abandonFrame), to: holder) }
            }
            throw error
        }
        state.withLockedValue { state in
            state.edge[sessionID]?.opened = true
            state.edge[sessionID]?.lastConfirmed = .now
        }
    }

    /// Send one more message for a remote session. Await each call before the
    /// next one: that is what keeps them in order and paces the sender.
    func send(sessionID: String, _ envelope: MessageEnvelope) async throws {
        guard let session = state.withLockedValue({ $0.edge[sessionID] }) else { throw RelayError.notOpen }
        let reply = try await call(
            .send(sessionID: sessionID, envelope: WireProtocol.encodeEnvelope(envelope)), to: session.holder)
        guard reply.known else { throw RelayError.notOpen }
    }

    /// End a remote session from the client's side with a last message for the agent.
    func end(sessionID: String, _ envelope: MessageEnvelope) async throws {
        guard let session = state.withLockedValue({ $0.edge.removeValue(forKey: sessionID) }) else { return }
        _ = try await call(
            .end(sessionID: sessionID, envelope: WireProtocol.encodeEnvelope(envelope)), to: session.holder)
    }

    /// Like `end`, for a caller that can't wait for the acknowledgement. If the
    /// message is lost, the holder stops the session when its lease runs out.
    func endWithoutWaiting(sessionID: String, _ message: some WebSocketMessage) {
        guard let session = state.withLockedValue({ $0.edge.removeValue(forKey: sessionID) }),
            let frame = try? WireProtocol.encodeEnvelope(MessageEnvelope(message: message))
        else { return }
        Task { _ = try? await call(.end(sessionID: sessionID, envelope: frame), to: session.holder) }
    }

    /// Forget a session that ended by itself. Safe for any session.
    func finish(sessionID: String) {
        state.withLockedValue { _ = $0.edge.removeValue(forKey: sessionID) }
    }

    // MARK: Holder

    /// Pass an agent's message to the replica that opened the session.
    ///
    /// Returns false when no other replica opened it, so the caller handles the
    /// message itself.
    ///
    /// - Parameters:
    ///   - output: set for output, which counts against the session's limit and
    ///     is joined while it waits.
    ///   - isLast: the agent has nothing more to say about this session.
    func forward(
        sessionID: String, agentKey: String, _ envelope: MessageEnvelope, output: Output? = nil,
        isLast: Bool = false
    ) -> Bool {
        enum Outcome {
            case notHeld, taken, startDraining, wrongAgent, overflow(agentKey: String, abandon: Data, draining: Bool)
        }
        guard state.withLockedValue({ $0.held[sessionID] != nil }) else { return false }
        let message: Queued
        if let output {
            message = .output(output)
        } else {
            guard let frame = try? WireProtocol.encodeEnvelope(envelope) else { return true }
            message = .frame(frame)
        }
        let admission = app.interactiveSessionAdmission

        let outcome = state.withLockedValue { state -> Outcome in
            // Taken out, so that changing its queue doesn't copy it.
            guard var session = state.held.removeValue(forKey: sessionID) else { return .notHeld }
            defer { state.held[sessionID] = session }
            // Only the agent the session was opened on may speak for it.
            guard session.agentKey == agentKey else { return .wrongAgent }
            guard !session.finishing else { return .taken }
            if let output, let limit = session.outputLimit {
                guard session.forwardedOutput <= limit else { return .taken }
                session.forwardedOutput += output.data.count
            }
            let joins = session.canJoin(output)
            let size = joins ? message.size - Queued.overhead : message.size
            // Bytes are the only limit. A message without any has its overhead
            // counted, and a limit on their number would end commands that
            // print many small pieces.
            guard size <= admission.limits.sessionBytes - session.queuedBytes, admission.reserveBytes(size) else {
                // Skipping output would corrupt the stream, so this ends it.
                session.finishing = true
                session.lost = "Session closed: output arrived faster than it could be relayed"
                let draining = session.draining
                session.draining = true
                return .overflow(agentKey: session.agentKey, abandon: session.abandon, draining: draining)
            }
            if joins, let output, case .output(var last) = session.queue.popLast() {
                last.data.append(output.data)
                session.queue.append(.output(last))
            } else {
                session.queue.append(message)
            }
            session.queuedBytes += size
            session.finishing = isLast
            guard !session.draining else { return .taken }
            session.draining = true
            return .startDraining
        }

        switch outcome {
        case .notHeld:
            return false
        case .taken:
            break
        case .startDraining:
            Task { await drain(sessionID) }
        case .wrongAgent:
            app.logger.warning(
                "Dropping a message from an agent that does not own the session",
                metadata: [
                    "strato.session.id": .string(sessionID), "strato.agent.identity": .string(agentKey),
                ])
        case .overflow(let agentKey, let abandon, let draining):
            app.logger.warning(
                "Closing a relayed session: its output outran the relay",
                metadata: ["strato.session.id": .string(sessionID)])
            app.websocketManager.getConnection(agentKey: agentKey)?.send(abandon)
            if !draining { Task { await drain(sessionID) } }
        }
        return true
    }

    /// The agent's socket is gone: tell every replica with a session on it.
    func agentLost(agentKey: String, reason: String) {
        let idle = state.withLockedValue { state -> [String] in
            var idle: [String] = []
            for (id, var session) in state.held where session.agentKey == agentKey && !session.finishing {
                session.finishing = true
                session.lost = reason
                if !session.draining {
                    session.draining = true
                    idle.append(id)
                }
                state.held[id] = session
            }
            return idle
        }
        for id in idle { Task { await drain(id) } }
    }

    /// Send a held session's queue, one acknowledged batch at a time. Exactly
    /// one drain runs per session, guarded by `draining`.
    private func drain(_ sessionID: String) async {
        struct Batch {
            let session: HeldSession
            let messages: [Queued]
            let bytes: Int
            let lost: String?
        }
        while true {
            let batch = state.withLockedValue { state -> Batch? in
                guard var session = state.held[sessionID] else { return nil }
                var count = 0
                var bytes = 0
                while count < session.queue.count, count == 0 || bytes + session.queue[count].size <= Self.batchBytes {
                    bytes += session.queue[count].size
                    count += 1
                }
                let messages = Array(session.queue.prefix(count))
                session.queue.removeFirst(count)
                session.queuedBytes -= bytes
                // The loss is reported after everything the agent did say.
                let lost = session.queue.isEmpty ? session.lost : nil
                if lost != nil { session.lost = nil }
                if messages.isEmpty, lost == nil {
                    session.draining = false
                    if session.finishing { session.deadline?.cancel() }
                    state.held[sessionID] = session.finishing ? nil : session
                    return nil
                }
                state.held[sessionID] = session
                return Batch(session: session, messages: messages, bytes: bytes, lost: lost)
            }
            guard let batch else { return }

            var failure: String?
            do {
                let reply = try await call(
                    .deliver(
                        sessionID: sessionID, kind: batch.session.kind, agentKey: batch.session.agentKey,
                        envelopes: batch.messages.map { try $0.frame() }, lost: batch.lost),
                    to: batch.session.edge)
                if !reply.known { failure = "its client is gone" }
            } catch {
                failure = error.localizedDescription
            }
            app.interactiveSessionAdmission.releaseBytes(batch.bytes)
            if let failure {
                abandon(sessionID, because: failure)
                return
            }
        }
    }

    /// End a held session without its edge: stop it on the agent and forget it.
    private func abandon(_ sessionID: String, because reason: String) {
        guard let session = removeHeld(sessionID) else { return }
        // A finishing session already ended on the agent, or was told to.
        guard !session.finishing else { return }
        app.logger.warning(
            "Stopping a relayed session on its agent: \(reason)",
            metadata: [
                "strato.session.id": .string(sessionID), "strato.agent.identity": .string(session.agentKey),
            ])
        app.websocketManager.getConnection(agentKey: session.agentKey)?.send(session.abandon)
    }

    /// Tell the agent to stop a session when its time is up, unless it ends
    /// before that. Its answer goes to the edge like everything else.
    private func stopHeld(_ sessionID: String, after delay: Duration) -> Task<Void, any Error> {
        Task { [weak self] in
            try await Task.sleep(for: delay)
            guard let self, let session = state.withLockedValue({ $0.held[sessionID] }), !session.finishing
            else { return }
            app.websocketManager.getConnection(agentKey: session.agentKey)?.send(session.abandon)
        }
    }

    private func removeHeld(_ sessionID: String) -> HeldSession? {
        guard let session = state.withLockedValue({ $0.held.removeValue(forKey: sessionID) }) else { return nil }
        session.deadline?.cancel()
        app.interactiveSessionAdmission.releaseBytes(session.queuedBytes)
        return session
    }

    // MARK: Leases

    /// Renew what this replica opened and drop what nobody renews. Runs on the
    /// exec maintenance tick (10 s).
    func maintain(now: ContinuousClock.Instant = .now) async {
        let (byHolder, expired) = state.withLockedValue { state -> ([String: [String]], [String]) in
            var byHolder: [String: [String]] = [:]
            for (id, session) in state.edge where session.opened {
                byHolder[session.holder, default: []].append(id)
            }
            let expired = state.held.filter { $0.value.lastRenewed.duration(to: now) >= Self.leaseDuration }
            return (byHolder, Array(expired.keys))
        }
        for id in expired { abandon(id, because: "the replica that opened it stopped renewing it") }

        await withTaskGroup(of: Void.self) { group in
            for (holder, ids) in byHolder {
                group.addTask { await self.renew(ids, on: holder, now: now) }
            }
        }
    }

    private func renew(_ sessionIDs: [String], on holder: String, now: ContinuousClock.Instant) async {
        let gone: [String]
        do {
            let unknown = Set(try await call(.renew(sessionIDs: sessionIDs), to: holder).unknown)
            state.withLockedValue { state in
                for id in sessionIDs where !unknown.contains(id) { state.edge[id]?.lastConfirmed = now }
            }
            gone = Array(unknown)
        } catch {
            gone = state.withLockedValue { state in
                sessionIDs.filter { id in
                    guard let session = state.edge[id] else { return false }
                    return session.lastConfirmed.duration(to: now) >= Self.edgeGiveUp
                }
            }
        }
        for id in gone {
            guard let session = state.withLockedValue({ $0.edge.removeValue(forKey: id) }) else { continue }
            await receive(
                session.kind, sessionID: id, agentKey: session.agentKey,
                .lost(reason: "The connection to the agent was lost"))
        }
    }

    // MARK: Answering other replicas

    private func answer(_ call: Call, from replica: String) async throws -> Reply {
        switch call {
        case .open(let sessionID, let kind, let agentKey, let first, let abandon, let outputLimit, let stopAfter):
            guard let socket = app.websocketManager.getConnection(agentKey: agentKey) else {
                throw RelayError.agentNotConnected
            }
            try state.withLockedValue { state in
                guard state.held[sessionID] == nil else { throw RelayError.alreadyOpen }
                state.held[sessionID] = HeldSession(
                    kind: kind, agentKey: agentKey, edge: replica, abandon: abandon, outputLimit: outputLimit,
                    deadline: stopAfter.map { stopHeld(sessionID, after: .seconds($0)) }, lastRenewed: .now)
                // Under the lock, so that nothing for the session overtakes it.
                socket.send(first)
            }
            return Reply()

        case .send(let sessionID, let envelope):
            guard let session = heldSession(sessionID, openedBy: replica), !session.finishing else {
                return Reply(known: false)
            }
            guard let socket = app.websocketManager.getConnection(agentKey: session.agentKey) else {
                throw RelayError.agentNotConnected
            }
            socket.send(envelope)
            return Reply()

        case .end(let sessionID, let envelope):
            guard let session = heldSession(sessionID, openedBy: replica) else { return Reply(known: false) }
            _ = removeHeld(sessionID)
            app.websocketManager.getConnection(agentKey: session.agentKey)?.send(envelope)
            return Reply()

        case .renew(let sessionIDs):
            let unknown = state.withLockedValue { state in
                sessionIDs.filter { id in
                    guard state.held[id]?.edge == replica else { return true }
                    state.held[id]?.lastRenewed = .now
                    return false
                }
            }
            return Reply(unknown: unknown)

        case .deliver(let sessionID, let kind, let agentKey, let envelopes, let lost):
            // Only the replica the session was opened on may answer for it.
            guard let session = state.withLockedValue({ $0.edge[sessionID] }), session.holder == replica,
                session.agentKey == agentKey, session.kind == kind
            else { return Reply(known: false) }
            for frame in envelopes {
                let envelope = try WireProtocol.decodeEnvelope(frame)
                guard await receive(kind, sessionID: sessionID, agentKey: agentKey, .envelope(envelope)) else {
                    finish(sessionID: sessionID)
                    return Reply(known: false)
                }
            }
            if let lost {
                finish(sessionID: sessionID)
                await receive(kind, sessionID: sessionID, agentKey: agentKey, .lost(reason: lost))
            }
            return Reply()
        }
    }

    private func heldSession(_ sessionID: String, openedBy replica: String) -> HeldSession? {
        state.withLockedValue { state in
            guard let session = state.held[sessionID], session.edge == replica else { return nil }
            return session
        }
    }

    @discardableResult
    private func receive(
        _ kind: AgentSessionKind, sessionID: String, agentKey: String, _ event: AgentSessionEvent
    ) async -> Bool {
        guard let receiver = state.withLockedValue({ $0.receivers[kind] }) else { return false }
        return await receiver(sessionID, agentKey, event)
    }

    // MARK: Encoding

    @discardableResult
    private func call(_ call: Call, to replica: String) async throws -> Reply {
        let answer = try await app.replicaBridge.call(topic: Self.topic, body: Self.encode(call), replicaId: replica)
        guard let answer else { return Reply() }
        return try JSONDecoder().decode(Reply.self, from: Data(answer.utf8))
    }

    private static func encode(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}

// MARK: - Application

extension Application {
    private struct AgentSessionRelayKey: StorageKey, LockKey {
        typealias Value = AgentSessionRelay
    }

    /// Live agent sessions whose client and agent are on different replicas.
    var agentSessionRelay: AgentSessionRelay {
        lazyService(AgentSessionRelayKey.self) { AgentSessionRelay(app: self) }
    }
}
