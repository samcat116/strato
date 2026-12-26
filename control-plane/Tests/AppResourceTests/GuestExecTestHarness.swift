import Fluent
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import StratoShared
import Testing
import Vapor

import AppTestSupport
@testable import App

// Fixtures for tests that run guest exec over real sockets: a running server, a
// registered agent, and a client that attaches or calls the API.

struct ExecMintRequest: Content {
    let command: [String]
    let env: [String: String]?
    let workingDir: String?
    let tty: Bool?
    let rows: Int?
    let cols: Int?
    let outputMode: String?
}

struct ExecMintResponse: Content {
    let sessionId: String
    let websocketPath: String
    let expiresAt: Date
    let outputMode: String?
}

enum ExecTestOutputMode: String, CaseIterable, Sendable {
    case raw
    case multiplexed

    func frame(streamTag: UInt8, payload: Data) -> Data {
        switch self {
        case .raw:
            payload
        case .multiplexed:
            Data([streamTag]) + payload
        }
    }
}

// MARK: - Running-server harness (mirrors AgentWebSocketIntegrationTests)

func withRunningExecApp(
    includeAuditReads: Bool = false,
    _ test: (Application, Int) async throws -> Void
) async throws {
    try await withTestApp { app in
        if includeAuditReads {
            var config = AuditConfig.fromConfiguration(app.controlPlaneConfiguration)
            config.includeReads = true
            app.audit = AuditService(app: app, config: config)
        }
        try await app.server.start(address: .hostname("127.0.0.1", port: 0))
        do {
            guard let port = app.http.server.shared.localAddress?.port else {
                Issue.record("HTTP server did not report a bound port")
                await drainAndStopExecServer(app)
                return
            }
            try await test(app, port)
        } catch {
            await drainAndStopExecServer(app)
            throw error
        }
        await drainAndStopExecServer(app)
    }
}

/// Stop the server and wait for the agent controller's fire-and-forget
/// teardown (agent offline marking, post-registration sync) to finish touching
/// the database before the pool shuts down.
func drainAndStopExecServer(_ app: Application) async {
    await app.server.shutdown()
    for iteration in 0..<200 {
        try? await Task.sleep(for: .milliseconds(10))
        let agents = (try? await Agent.query(on: app.db).all()) ?? []
        let stillOnline = agents.contains { $0.status == .online }
        if !stillOnline && iteration >= 3 {
            break
        }
    }
}

// MARK: - WebSocket test client

enum WSFrame: Equatable, Sendable {
    case text(String)
    case binary(Data)
}

/// A thin async wrapper around a WebSocketKit client connection: collects
/// inbound frames into an async queue and exposes them with a timeout. Used
/// for both sides of the relay (the fake agent and the fake browser).
final class ExecWSClient: Sendable {
    private let ws: WebSocket
    private let frames: ExecFrameCollector

    private init(ws: WebSocket, frames: ExecFrameCollector) {
        self.ws = ws
        self.frames = frames
    }

    static func connect(
        url: String,
        headers: HTTPHeaders,
        on eventLoopGroup: any EventLoopGroup
    ) async throws -> ExecWSClient {
        let frames = ExecFrameCollector()
        // One consumer, so frames reach the collector in arrival order.
        let (inbound, inboundContinuation) = AsyncStream.makeStream(of: WSFrame.self)
        Task { for await frame in inbound { await frames.deliver(frame) } }

        let ws: WebSocket = try await withCheckedThrowingContinuation { continuation in
            let resumed = NIOLockedValueBox(false)
            let future = WebSocket.connect(
                to: url, headers: headers,
                // What the real agent accepts.
                configuration: .init(maxFrameSize: 1 << 24), on: eventLoopGroup
            ) { ws in
                ws.onBinary { _, buffer in
                    let data = Data(buffer.readableBytesView)
                    inboundContinuation.yield(.binary(data))
                }
                ws.onText { _, string in
                    inboundContinuation.yield(.text(string))
                }
                ws.onClose.whenComplete { _ in inboundContinuation.finish() }
                let shouldResume = resumed.withLockedValue { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: ws)
                }
            }
            future.whenFailure { error in
                let shouldResume = resumed.withLockedValue { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume(throwing: error)
                }
            }
        }
        return ExecWSClient(ws: ws, frames: frames)
    }

    func send(text: String) {
        ws.send(text)
    }

    func send(binary: Data) {
        ws.send([UInt8](binary))
    }

    // Timeouts are generous: CI runs the suite with `--parallel` on a cold
    // runner, where event-loop scheduling can stall for many seconds while
    // dozens of suites start up. On the happy path the waits return
    // immediately, so the headroom costs nothing.
    func nextFrame(timeout: Duration = .seconds(30)) async throws -> WSFrame {
        guard let frame = try await withExecTimeout(timeout, { [frames] in await frames.next() }) else {
            throw ExecTimeoutError()
        }
        return frame
    }

    /// Await the next inbound frame decoded as a browser-facing JSON control
    /// frame (`{"type": ..., "exitCode": ..., "message": ...}`).
    func nextControlFrame(timeout: Duration = .seconds(30)) async throws -> ControlFrame {
        let frame = try await nextFrame(timeout: timeout)
        guard case .text(let text) = frame else {
            throw ExecUnexpectedFrameError(frame: frame)
        }
        return try JSONDecoder().decode(ControlFrame.self, from: Data(text.utf8))
    }

    struct ControlFrame: Decodable {
        let type: String
        let exitCode: Int?
        let message: String?
    }

    /// Await the next inbound frame decoded as a wire envelope, optionally
    /// skipping other envelope types that share the socket.
    func nextEnvelope(
        skipping: Set<MessageType> = [],
        timeout: Duration = .seconds(30)
    ) async throws -> MessageEnvelope {
        while true {
            let frame = try await nextFrame(timeout: timeout)
            guard case .binary(let data) = frame else { throw ExecUnexpectedFrameError(frame: frame) }
            let envelope = try WireProtocol.decodeEnvelope(data)
            if skipping.contains(envelope.type) { continue }
            return envelope
        }
    }

    /// Polls rather than awaiting `onClose.get()`: the future wait is not
    /// cancellation-aware, and on a timeout the task group would wait forever
    /// on a close that can only arrive after test teardown.
    func waitForClose(timeout: Duration = .seconds(30)) async throws {
        _ = try await withExecTimeout(timeout) { [ws] () -> Bool? in
            while !ws.isClosed {
                do {
                    try await Task.sleep(for: .milliseconds(10))
                } catch {
                    return nil
                }
            }
            return true
        }
    }

    func close() async throws {
        try await ws.close().get()
    }
}

/// Serializes inbound WebSocket frames (delivered on NIO event loops) into an
/// async queue a single consumer can await.
///
/// The wait is cancellation-aware and resumes with nil on cancellation. This
/// is load-bearing for `withExecTimeout`: `withThrowingTaskGroup` waits for
/// its cancelled children before returning, so a wait that ignored
/// cancellation would turn every real timeout into a suite-wide hang instead
/// of an `ExecTimeoutError`.
actor ExecFrameCollector {
    private var buffered: [WSFrame] = []
    private var waiter: (id: UInt64, continuation: CheckedContinuation<WSFrame?, Never>)?
    private var nextWaiterID: UInt64 = 0

    func deliver(_ frame: WSFrame) {
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume(returning: frame)
        } else {
            buffered.append(frame)
        }
    }

    func next() async -> WSFrame? {
        if !buffered.isEmpty {
            return buffered.removeFirst()
        }
        let id = nextWaiterID
        nextWaiterID += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Cancellation that lands before the waiter is armed is caught
                // here; cancellation after runs cancelWaiter, which resumes it.
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else {
                    waiter = (id, continuation)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UInt64) {
        guard let waiter, waiter.id == id else { return }
        self.waiter = nil
        waiter.continuation.resume(returning: nil)
    }
}

struct ExecTimeoutError: Error {}

struct ExecUnexpectedFrameError: Error {
    let frame: WSFrame
}

func withExecTimeout<T: Sendable>(
    _ timeout: Duration,
    _ operation: @escaping @Sendable () async -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw ExecTimeoutError()
        }
        guard let result = try await group.next() else { throw ExecTimeoutError() }
        group.cancelAll()
        return result
    }
}

func encodeEnvelope<T: WebSocketMessage>(_ message: T) throws -> Data {
    try WireProtocol.encodeEnvelope(message)
}

/// A VM-vsock and sandbox-capable agent at the current wire protocol version.
func encodeGuestExecAgentRegister(agentName: String) throws -> Data {
    try encodeEnvelope(
        AgentRegisterMessage(
            agentId: agentName,
            hostname: "test-host",
            version: "1.0.0",
            resources: AgentResources(
                totalCPU: 16,
                availableCPU: 16,
                totalMemory: 1 << 34,
                availableMemory: 1 << 34,
                totalDisk: 1 << 40,
                availableDisk: 1 << 40
            ),
            hypervisors: [
                HypervisorSupport(
                    type: .qemu,
                    available: true,
                    accelerated: true,
                    supportsVsock: true,
                    supportsGuestExec: true)
            ],
            protocolOffer: .with { $0.major = UInt32(Int(AgentProtocolCompatibility.major)) },
            sandboxCapable: true
        ))
}

// MARK: - Fixtures

/// A connected agent, a running sandbox and VM on it, and an admin's API key.
struct ExecFixture: Sendable {
    let agent: ExecWSClient
    let agentName: String
    let apiKey: String
    let userID: UUID
    let sandboxID: UUID
    let vmID: UUID

    var agentKey: String { "spiffe://strato.local/agent/\(agentName)" }

    /// - Parameters:
    ///   - app: any replica; only its database is used.
    ///   - agentPort: the replica the agent connects to.
    static func make(on app: Application, agentApp: Application, agentPort: Int) async throws -> ExecFixture {
        let agentName = "exec-fixture-agent"
        agentApp.spireService = SPIREService(
            config: SPIREServiceConfig(enabled: true, trustDomain: "strato.local"),
            logger: agentApp.logger, httpClient: agentApp.client)
        let org = Organization(name: "Exec Fixture Org", description: "org for exec tests")
        try await org.save(on: app.db)
        let scope = OrganizationScope.organization(try org.requireID())
        let site = Site(name: "exec-fixture-site", organizationScope: scope)
        try await site.save(on: app.db)
        try await AgentEnrollment(
            agentName: agentName, spiffeID: "spiffe://strato.local/agent/\(agentName)", expirationHours: 1,
            siteID: try site.requireID(), organizationScope: scope
        ).save(on: app.db)

        let agent = try await connectAgent(named: agentName, port: agentPort, on: agentApp)

        let builder = TestDataBuilder(db: app.db)
        let user = try await builder.createUser(
            username: "execfixture", email: "execfixture@example.com", displayName: "Exec Fixture",
            isSystemAdmin: true)
        let project = try await builder.createProject(name: "Exec Fixture", description: "p", organization: org)
        let agentRow = try #require(try await Agent.query(on: app.db).filter(\.$name == agentName).first())
        let hypervisorID = try agentRow.requireID().uuidString

        let sandbox = try await builder.createSandbox(name: "exec-fixture-sb", project: project)
        sandbox.hypervisorId = hypervisorID
        sandbox.setStatus(.running)
        sandbox.desiredStatus = .running
        try await sandbox.save(on: app.db)
        let vm = try await builder.createVM(name: "exec-fixture-vm", project: project)
        vm.hypervisorId = hypervisorID
        vm.guestAgentEnabled = true
        vm.setStatus(.running)
        try await vm.save(on: app.db)

        return ExecFixture(
            agent: agent, agentName: agentName, apiKey: try await user.generateAPIKey(on: app.db),
            userID: try user.requireID(), sandboxID: try sandbox.requireID(), vmID: try vm.requireID())
    }

    /// Connect and register through the production handshake.
    static func connectAgent(named name: String, port: Int, on app: Application) async throws -> ExecWSClient {
        var headers = HTTPHeaders()
        headers.add(name: "X-Forwarded-Client-Cert", value: "URI=spiffe://strato.local/agent/\(name)")
        let agent = try await ExecWSClient.connect(
            url: "ws://127.0.0.1:\(port)/agent/ws?name=\(name)", headers: headers, on: app.eventLoopGroup)
        agent.send(binary: try encodeGuestExecAgentRegister(agentName: name))
        #expect(try await agent.nextEnvelope(skipping: [.desiredState]).type == .agentRegisterResponse)
        return agent
    }

    func path(_ kind: GuestResourceKind) -> String {
        kind == .sandbox ? "/api/sandboxes/\(sandboxID)" : "/api/vms/\(vmID)"
    }

    func mint(
        _ kind: GuestResourceKind, port: Int, tty: Bool = false, outputMode: ExecTestOutputMode = .multiplexed,
        on app: Application
    ) async throws -> ClientResponse {
        try await app.client.post(URI(string: "http://127.0.0.1:\(port)\(path(kind))/exec")) { req in
            req.headers.bearerAuthorization = .init(token: apiKey)
            try req.content.encode(
                ExecMintRequest(
                    command: ["/bin/cat"], env: nil, workingDir: nil, tty: tty, rows: nil, cols: nil,
                    outputMode: outputMode.rawValue))
        }
    }

    func attach(
        _ session: ExecMintResponse, key: String? = nil, port: Int, on app: Application
    ) async throws -> ExecWSClient {
        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: key ?? apiKey)
        return try await ExecWSClient.connect(
            url: "ws://127.0.0.1:\(port)\(session.websocketPath)", headers: headers, on: app.eventLoopGroup)
    }

    /// The next message for the agent that isn't a routine sync.
    func nextForAgent() async throws -> MessageEnvelope {
        try await agent.nextEnvelope(skipping: [.desiredState])
    }

    func report(_ message: some WebSocketMessage) throws {
        agent.send(binary: try encodeEnvelope(message))
    }
}

/// Two running replicas over one database and one coordination store. The
/// fixture's agent is connected to `holder`; clients use `edge` or either one.
struct ExecReplicas {
    let edge: Application
    let edgePort: Int
    let holder: Application
    let holderPort: Int
    let store: InMemoryCoordinationStore
    let fixture: ExecFixture
}

func withExecReplicas(_ test: (ExecReplicas) async throws -> Void) async throws {
    let store = InMemoryCoordinationStore()
    try await withTestApp(
        configureApp: { app in
            try await configure(app)
            app.coordination = CoordinationService(store: store, logger: app.logger)
        },
        { holder in
            let database = try #require(holder.storage[TestDatabaseNameKey.self])
            let edge = try await Application.makeForTesting(database: database, owningDatabase: false)
            var agent: ExecWSClient?
            do {
                try await configure(edge)
                edge.guardrailAnalyzer = PermissiveGuardrailAnalyzer()
                edge.coordination = CoordinationService(store: store, logger: edge.logger)
                for app in [holder, edge] {
                    try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                    _ = app.agentService
                    // Calls need both reply and request channels on both replicas.
                    let channel = CoordinationService.rpcReplyChannel(replicaId: app.replicaID)
                    for _ in 0..<500 where await store.subscriberCount(channel: channel) == 0 {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                let edgePort = try #require(edge.http.server.shared.localAddress?.port)
                let holderPort = try #require(holder.http.server.shared.localAddress?.port)
                let fixture = try await ExecFixture.make(on: edge, agentApp: holder, agentPort: holderPort)
                agent = fixture.agent
                try await test(
                    ExecReplicas(
                        edge: edge, edgePort: edgePort, holder: holder, holderPort: holderPort, store: store,
                        fixture: fixture))
            } catch {
                await stopExecReplicas(edge: edge, holder: holder, store: store, agent: agent)
                throw error
            }
            await stopExecReplicas(edge: edge, holder: holder, store: store, agent: agent)
        })
}

private func stopExecReplicas(
    edge: Application, holder: Application, store: InMemoryCoordinationStore, agent: ExecWSClient?
) async {
    // Its close handler needs the database, so it runs before the shutdown.
    try? await agent?.close()
    await edge.server.shutdown()
    await drainAndStopExecServer(holder)
    // The store outlives the edge: nothing published later may reach it.
    await store.setPublishDeliveryEnabled(false)
    await edge.backgroundTasks.drain(timeout: .seconds(10))
    try? await edge.asyncShutdown()
}

/// An agent's messages as its socket delivers them, for tests without one.
extension GuestExecSessionManager {
    func agentStarted(_ sessionId: String, from agentKey: String, at timestamp: Date? = nil) async throws {
        try await handleAgentMessage(
            MessageEnvelope(message: GuestExecStartedMessage(sessionId: sessionId)), fromAgentKey: agentKey,
            timestamp: timestamp)
    }

    func agentExited(
        _ sessionId: String, from agentKey: String, exitCode: Int, at timestamp: Date? = nil
    ) async throws {
        try await handleAgentMessage(
            MessageEnvelope(message: GuestExecExitMessage(sessionId: sessionId, exitCode: exitCode)),
            fromAgentKey: agentKey, timestamp: timestamp)
    }

    func agentClosed(_ sessionId: String, from agentKey: String, reason: String?) async throws {
        try await handleAgentMessage(
            MessageEnvelope(message: GuestExecClosedMessage(sessionId: sessionId, reason: reason)),
            fromAgentKey: agentKey)
    }
}
