import Fluent
import Foundation
import StratoShared
import Vapor

/// A two-way byte stream to something inside a running sandbox.
///
/// One task may read and one may write at a time. Call ``close()`` when done
/// with it, on every path: until then it holds a connection inside the sandbox
/// and keeps the sandbox from expiring as idle.
struct SandboxStream: Sendable {
    fileprivate let id: String
    fileprivate let bytes: FlowControlledStream
    fileprivate let manager: SandboxStreamManager

    /// The next bytes, or `nil` when the far end has sent everything. Throws
    /// when the stream was cut off before that.
    func read() async throws -> Data? { try await bytes.read() }

    /// Waits until the far end has room for `data`.
    func write(_ data: Data) async throws { try await bytes.write(data) }

    /// Tells the far end that nothing more will be written. Reading goes on.
    func endWriting() async throws { try await bytes.endWriting() }

    /// Safe to call more than once, and after the far end has closed.
    func close() async { await manager.close(id) }
}

/// Opens byte streams into sandboxes over their agent's WebSocket (STR-318).
///
/// Callers authorize first; this checks only that the sandbox can be reached.
/// Like exec, it needs the replica that holds the agent's socket.
actor SandboxStreamManager {
    /// The guest refuses more than this many connections itself.
    static let maxStreamsPerSandbox = 128
    /// Bounds what one agent can have on its way to this replica, together with
    /// `SandboxStreamLimits.window`; see `AgentWebSocketFrameProcessor`.
    static let maxStreamsPerAgent = 256
    static let maxStreams = 1024
    static let openTimeout: Duration = .seconds(20)
    /// How often a sandbox with open streams is recorded as active.
    static let activityInterval: Duration = .seconds(20)

    private struct Session {
        let sandboxID: UUID
        let agentKey: String
        let bytes: FlowControlledStream
        var opening: CheckedContinuation<Void, any Error>?
    }

    private let app: Application
    private let send: @Sendable (any WebSocketMessage, _ agentKey: String) async throws -> Void
    private var sessions: [String: Session] = [:]
    /// When each sandbox was last recorded as active because of its streams.
    private var recordedActive: [UUID: ContinuousClock.Instant] = [:]
    private var activityTask: Task<Void, Never>?
    private var isShutDown = false

    /// `send` is for tests; the default writes to the agent's socket.
    init(
        app: Application,
        send: (@Sendable (any WebSocketMessage, _ agentKey: String) async throws -> Void)? = nil
    ) {
        self.app = app
        self.send =
            send ?? { message, agentKey in
                guard let websocket = app.websocketManager.getConnection(agentKey: agentKey) else {
                    throw SandboxStreamError(.unavailable, "The sandbox's agent is not connected")
                }
                try await websocket.send([UInt8](WireProtocol.encodeEnvelope(message)))
            }
    }

    var openStreams: Int { sessions.count }

    // MARK: - Opening and closing

    /// Connects to `target` inside a running sandbox. Throws `SandboxStreamError`
    /// when the sandbox, its agent or the target cannot be reached.
    func open(sandboxID: UUID, target: SandboxStreamTarget) async throws -> SandboxStream {
        let agentKey = try await agentKey(serving: target, of: sandboxID)
        try await recordActivity(sandboxID, ifOlderThan: Self.activityInterval)
        return try await open(sandboxID: sandboxID, agentKey: agentKey, target: target)
    }

    private func open(sandboxID: UUID, agentKey: String, target: SandboxStreamTarget) async throws -> SandboxStream {
        try admit(sandboxID: sandboxID, agentKey: agentKey)

        let id = UUID().uuidString
        let bytes = FlowControlledStream(window: SandboxStreamLimits.window) { [send] frame in
            switch frame {
            case .data(let data, let end):
                try await send(SandboxStreamDataMessage(sessionID: id, data: data, end: end), agentKey)
            case .window(let count):
                try await send(SandboxStreamWindowMessage(sessionID: id, bytes: count), agentKey)
            }
        }
        sessions[id] = Session(sandboxID: sandboxID, agentKey: agentKey, bytes: bytes)
        streamCountChanged()

        let timeout = Task {
            try await Task.sleep(for: Self.openTimeout)
            await self.fail(id, SandboxStreamError(.failed, "The sandbox did not answer in time"), tellAgent: true)
        }
        defer { timeout.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    sessions[id]?.opening = continuation
                    Task {
                        do {
                            try await send(
                                SandboxStreamOpenMessage(
                                    sessionID: id, sandboxID: sandboxID.uuidString, target: target,
                                    window: SandboxStreamLimits.window), agentKey)
                        } catch {
                            await fail(id, error, tellAgent: false)
                        }
                    }
                }
            } onCancel: {
                Task { await self.fail(id, CancellationError(), tellAgent: true) }
            }
        } catch {
            await fail(id, error, tellAgent: true)
            throw error
        }
        return SandboxStream(id: id, bytes: bytes, manager: self)
    }

    fileprivate func close(_ id: String) async {
        await fail(id, SandboxStreamError(.cancelled), tellAgent: true)
    }

    /// Ends a stream from this side. Does nothing if it has already ended.
    private func fail(_ id: String, _ error: any Error, tellAgent: Bool) async {
        guard let session = remove(id) else { return }
        session.opening?.resume(throwing: error)
        await session.bytes.close(error: error)
        if tellAgent {
            try? await send(SandboxStreamCloseMessage(sessionID: id, reason: .cancelled), session.agentKey)
        }
    }

    private func remove(_ id: String) -> Session? {
        guard let session = sessions.removeValue(forKey: id) else { return nil }
        streamCountChanged()
        return session
    }

    private func admit(sandboxID: UUID, agentKey: String) throws {
        guard !isShutDown else { throw SandboxStreamError(.unavailable, "Strato is shutting down") }
        let refused: String? =
            if sessions.count >= Self.maxStreams {
                "replica"
            } else if sessions.values.count(where: { $0.agentKey == agentKey }) >= Self.maxStreamsPerAgent {
                "agent"
            } else if sessions.values.count(where: { $0.sandboxID == sandboxID }) >= Self.maxStreamsPerSandbox {
                "sandbox"
            } else {
                nil
            }
        guard let refused else { return }
        Telemetry.sandboxStreamRefused(limit: refused)
        throw SandboxStreamError(.unavailable, "Too many open connections; close some and try again")
    }

    /// Checks that the sandbox runs on an agent that is connected here and
    /// knows streams to such a target.
    private func agentKey(serving target: SandboxStreamTarget, of sandboxID: UUID) async throws -> String {
        guard let sandbox = try await Sandbox.find(sandboxID, on: app.db) else {
            throw SandboxStreamError(.unavailable, "The sandbox no longer exists")
        }
        guard sandbox.isRunning, sandbox.desiredStatus == .running else {
            throw SandboxStreamError(
                .unavailable, "The sandbox is not running (it is \(sandbox.status.protocolValue))")
        }
        guard let agentID = sandbox.hypervisorId.flatMap(UUID.init(uuidString:)),
            let agent = try await Agent.find(agentID, on: app.db)
        else { throw SandboxStreamError(.unavailable, "The sandbox is not placed on any agent") }

        guard app.websocketManager.getConnection(agentKey: agent.identity.key) != nil else {
            throw SandboxStreamError(
                .unavailable, "Agent '\(agent.name)' is not connected to this control-plane replica")
        }
        let agreement = try await AgentProtocolSession.load(agentID: agentID, on: app.db).agreement
        guard target.requiredCapabilities.allSatisfy(agreement.capabilities.contains) else {
            throw SandboxStreamError(
                .unsupported, "Agent '\(agent.name)' needs an update before it can do this")
        }
        return agent.identity.key
    }

    // MARK: - From the agent

    /// Messages for one stream must be passed in the order they arrived. Those
    /// for streams that have ended are ignored: some are always on their way
    /// when this side closes one.
    func receive(_ message: SandboxStreamOpenedMessage, fromAgentKey agentKey: String) async {
        guard let session = session(message.sessionID, of: agentKey), let opening = session.opening else { return }
        sessions[message.sessionID]?.opening = nil
        do {
            try await session.bytes.receiveCredit(Int(message.window))
            opening.resume()
        } catch {
            opening.resume(throwing: error)
        }
    }

    func receive(_ message: SandboxStreamDataMessage, fromAgentKey agentKey: String) async {
        await deliver(to: message.sessionID, of: agentKey) { try await $0.receive(message.data, end: message.end) }
    }

    func receive(_ message: SandboxStreamWindowMessage, fromAgentKey agentKey: String) async {
        await deliver(to: message.sessionID, of: agentKey) { try await $0.receiveCredit(Int(message.bytes)) }
    }

    func receive(_ message: SandboxStreamCloseMessage, fromAgentKey agentKey: String) async {
        guard session(message.sessionID, of: agentKey) != nil, let session = remove(message.sessionID) else { return }
        let error = SandboxStreamError(message.reason, message.optionalDetail)
        session.opening?.resume(throwing: error)
        await session.bytes.close(error: message.reason == .finished ? nil : error)
    }

    private func deliver(
        to id: String, of agentKey: String, _ body: (FlowControlledStream) async throws -> Void
    ) async {
        guard let session = session(id, of: agentKey), session.opening == nil else { return }
        do {
            try await body(session.bytes)
        } catch {
            app.logger.warning(
                "Closing a sandbox stream whose agent broke its flow control",
                metadata: [
                    "strato.session.id": .string(id), "strato.agent.identity": .string(agentKey),
                    "strato.sandbox.id": .string(session.sandboxID.uuidString),
                ])
            await fail(id, SandboxStreamError(.failed), tellAgent: true)
        }
    }

    /// An agent may only speak for streams that were opened on it.
    private func session(_ id: String, of agentKey: String) -> Session? {
        guard let session = sessions[id], session.agentKey == agentKey else { return nil }
        return session
    }

    /// The agent's socket is gone, and with it everything on it.
    func closeAll(forAgent agentKey: String, reason: String) async {
        for id in sessions.filter({ $0.value.agentKey == agentKey }).keys {
            await fail(id, SandboxStreamError(.failed, "Connection lost: \(reason)"), tellAgent: false)
        }
    }

    func shutdown() async {
        isShutDown = true
        for id in Array(sessions.keys) {
            await fail(id, SandboxStreamError(.unavailable, "Strato is shutting down"), tellAgent: true)
        }
        activityTask?.cancel()
        await activityTask?.value
        activityTask = nil
    }

    // MARK: - Activity

    private func streamCountChanged() {
        Telemetry.recordSandboxStreams(sessions.count)
        guard !sessions.isEmpty, activityTask == nil, !isShutDown else { return }
        activityTask = Task {
            while !Task.isCancelled, !sessions.isEmpty {
                try? await Task.sleep(for: Self.activityInterval)
                for sandboxID in Set(sessions.values.map(\.sandboxID)) where !Task.isCancelled {
                    try? await withBackgroundSpan("sandbox stream activity") {
                        try await recordActivity(sandboxID, ifOlderThan: .zero)
                    }
                }
            }
            activityEnded()
        }
    }

    private func activityEnded() {
        activityTask = nil
        recordedActive.removeAll()
        // A stream may have opened after the loop last looked.
        if !sessions.isEmpty { streamCountChanged() }
    }

    /// Moves the sandbox's expiry. A page load opens dozens of streams at once
    /// and each write locks the sandbox's row, so recent ones are not repeated.
    private func recordActivity(_ sandboxID: UUID, ifOlderThan age: Duration) async throws {
        let now = ContinuousClock.now
        if let last = recordedActive[sandboxID], now - last < age { return }
        recordedActive[sandboxID] = now
        do {
            try await SandboxActivityService.touch(id: sandboxID, on: app.db)
        } catch {
            recordedActive[sandboxID] = nil
            throw error
        }
    }
}

extension Application {
    private struct SandboxStreamManagerKey: StorageKey, LockKey {
        typealias Value = SandboxStreamManager
    }

    var sandboxStreams: SandboxStreamManager {
        get { lazyService(SandboxStreamManagerKey.self) { SandboxStreamManager(app: self) } }
        set { storage[SandboxStreamManagerKey.self] = newValue }
    }

    var sandboxStreamsIfCreated: SandboxStreamManager? { storage[SandboxStreamManagerKey.self] }
}

/// Ends streams, and the activity they record, before the database closes.
struct SandboxStreamLifecycleHandler: LifecycleHandler {
    func shutdownAsync(_ application: Application) async {
        await application.sandboxStreamsIfCreated?.shutdown()
    }
}
