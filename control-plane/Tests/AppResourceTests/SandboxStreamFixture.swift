import AppTestSupport
import Fluent
import Foundation
import NIOCore
import StratoShared
import Testing
import Vapor

@testable import App

/// What a server inside the simulated sandbox does with one connection.
typealias SimulatedServer = @Sendable (FlowControlledStream) async throws -> Void

/// What the simulated sandbox does with a file transfer.
typealias SimulatedFiles = @Sendable (SandboxStreamTarget, FlowControlledStream) async throws -> Void

/// A running control plane with an agent connected to it over a real socket.
/// The agent answers streams to one sandbox from `servers`, by port.
struct SandboxStreamFixture {
    let app: Application
    let baseURL: String
    let agent: SimulatedStreamAgent
    let sandbox: Sandbox
    let project: Project
    let organization: Organization
    let builder: TestDataBuilder
    /// A system administrator's API key.
    let apiKey: String
    let admin: User

    func sandboxID() throws -> String { try sandbox.requireID().uuidString.lowercased() }

    static func run(
        servers: [UInt16: SimulatedServer], files: SimulatedFiles? = nil, capabilities: [String]? = nil,
        _ test: (SandboxStreamFixture) async throws -> Void
    ) async throws {
        try await withTestApp { app in
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            var agent: SimulatedStreamAgent?
            do {
                let port = try #require(app.http.server.shared.localAddress?.port)
                let fixture = try await prepare(
                    app, port: port, servers: servers, files: files, capabilities: capabilities)
                agent = fixture.agent
                try await test(fixture)
            } catch {
                await stop(app, agent)
                throw error
            }
            await stop(app, agent)
        }
    }

    private static func prepare(
        _ app: Application, port: Int, servers: [UInt16: SimulatedServer], files: SimulatedFiles?,
        capabilities: [String]?
    ) async throws -> SandboxStreamFixture {
        app.spireService = SPIREService(
            config: SPIREServiceConfig(enabled: true, trustDomain: "strato.local"),
            logger: app.logger, httpClient: app.client)
        let builder = TestDataBuilder(db: app.db)
        let organization = try await builder.createOrganization(name: "Streams")
        let site = Site(name: "streams", organizationScope: .organization(try organization.requireID()))
        try await site.save(on: app.db)
        let name = "stream-agent"
        try await AgentEnrollment(
            agentName: name, spiffeID: "spiffe://strato.local/agent/\(name)", expirationHours: 1,
            siteID: try site.requireID(), organizationScope: .organization(try organization.requireID())
        ).save(on: app.db)

        let agent = try await SimulatedStreamAgent.connect(
            name: name, port: port, servers: servers, files: files, capabilities: capabilities, on: app.eventLoopGroup)
        let registered = try #require(try await Agent.query(on: app.db).filter(\.$name == name).first())

        let project = try await builder.createProject(
            name: "Streams", description: "", organization: organization)
        let sandbox = try await builder.createSandbox(name: "web", project: project)
        sandbox.hypervisorId = try registered.requireID().uuidString
        sandbox.setStatus(.running)
        sandbox.desiredStatus = .running
        try await sandbox.save(on: app.db)
        let admin = try await builder.createUser(
            username: "streams", email: "streams@example.com", isSystemAdmin: true)
        return SandboxStreamFixture(
            app: app, baseURL: "http://127.0.0.1:\(port)", agent: agent, sandbox: sandbox, project: project,
            organization: organization, builder: builder, apiKey: try await admin.generateAPIKey(on: app.db),
            admin: admin)
    }

    private static func stop(_ app: Application, _ agent: SimulatedStreamAgent?) async {
        await app.sandboxStreams.shutdown()
        try? await agent?.disconnect()
        await app.server.shutdown()
        // The agent's departure is still being written to the database.
        for _ in 0..<200 {
            try? await Task.sleep(for: .milliseconds(10))
            let agents = (try? await Agent.query(on: app.db).all()) ?? []
            if !agents.contains(where: { $0.status == .online }) { break }
        }
        try? await Task.sleep(for: .milliseconds(30))
    }
}

/// The agent's side of the stream protocol, over a genuine agent WebSocket.
actor SimulatedStreamAgent {
    private let websocket: WebSocket
    private let servers: [UInt16: SimulatedServer]
    private let files: SimulatedFiles?
    private var streams: [String: FlowControlledStream] = [:]
    /// Close messages the control plane sent.
    private(set) var closed: [String] = []

    private init(websocket: WebSocket, servers: [UInt16: SimulatedServer], files: SimulatedFiles?) {
        self.websocket = websocket
        self.servers = servers
        self.files = files
    }

    var openStreams: Int { streams.count }

    static func connect(
        name: String, port: Int, servers: [UInt16: SimulatedServer], files: SimulatedFiles?,
        capabilities: [String]?, on group: any EventLoopGroup
    ) async throws -> SimulatedStreamAgent {
        let (frames, queue) = AsyncStream.makeStream(of: Data.self)
        let websocket = try await withCheckedThrowingContinuation { continuation in
            WebSocket.connect(
                to: "ws://127.0.0.1:\(port)/agent/ws?name=\(name)",
                headers: ["X-Forwarded-Client-Cert": "URI=spiffe://strato.local/agent/\(name)"],
                configuration: .init(maxFrameSize: 1 << 20), on: group
            ) { websocket in
                websocket.onBinary { _, buffer in queue.yield(Data(buffer.readableBytesView)) }
                websocket.onClose.whenComplete { _ in queue.finish() }
                continuation.resume(returning: websocket)
            }.whenFailure { continuation.resume(throwing: $0) }
        }
        let agent = SimulatedStreamAgent(websocket: websocket, servers: servers, files: files)
        try await agent.send(
            AgentRegisterMessage(
                agentId: name, hostname: "test-host", version: "1.0.0",
                resources: AgentResources(
                    totalCPU: 16, availableCPU: 16, totalMemory: 1 << 34, availableMemory: 1 << 34,
                    totalDisk: 1 << 40, availableDisk: 1 << 40),
                hypervisors: [HypervisorSupport(type: .qemu, available: true, accelerated: true)],
                protocolOffer: .with {
                    $0.major = UInt32(AgentProtocolCompatibility.major)
                    $0.capabilities = capabilities ?? [AgentProtocolCompatibility.sandboxStreams]
                },
                sandboxCapable: true))

        let (registered, didRegister) = AsyncStream.makeStream(of: Void.self)
        Task {
            for await frame in frames {
                guard let envelope = try? WireProtocol.decodeEnvelope(frame) else { continue }
                if envelope.type == .agentRegisterResponse { didRegister.finish() }
                try? await agent.receive(envelope)
            }
            didRegister.finish()
            await agent.disconnected()
        }
        for await _ in registered {}
        return agent
    }

    func disconnect() async throws {
        if !websocket.isClosed { try await websocket.close() }
    }

    private func disconnected() async {
        for stream in streams.values { await stream.close(error: SandboxStreamError(.failed)) }
        streams = [:]
    }

    func send(_ message: any WebSocketMessage) async throws {
        try await websocket.send([UInt8](WireProtocol.encodeEnvelope(message)))
    }

    private func receive(_ envelope: MessageEnvelope) async throws {
        switch envelope.type {
        case .sandboxStreamOpen: try await open(envelope.decode(as: SandboxStreamOpenMessage.self))
        case .sandboxStreamData:
            let message = try envelope.decode(as: SandboxStreamDataMessage.self)
            try await streams[message.sessionID]?.receive(message.data, end: message.end)
        case .sandboxStreamWindow:
            let message = try envelope.decode(as: SandboxStreamWindowMessage.self)
            try await streams[message.sessionID]?.receiveCredit(Int(message.bytes))
        case .sandboxStreamClose:
            let message = try envelope.decode(as: SandboxStreamCloseMessage.self)
            closed.append(message.sessionID)
            await streams.removeValue(forKey: message.sessionID)?.close(error: SandboxStreamError(message.reason))
        default: break
        }
    }

    private func open(_ message: SandboxStreamOpenMessage) async throws {
        let id = message.sessionID
        let target = message.target
        var serve: SimulatedServer?
        if case .port(let port) = target.kind {
            serve = servers[UInt16(port.port)]
        } else if let files {
            serve = { stream in try await files(target, stream) }
        }
        guard let serve else {
            try await send(
                SandboxStreamCloseMessage(sessionID: id, reason: .refused, detail: "Nothing is listening on the port"))
            return
        }
        let stream = FlowControlledStream(
            window: SandboxStreamLimits.window, credit: Int(message.window)
        ) { frame in
            switch frame {
            case .data(let data, let end):
                try await self.send(SandboxStreamDataMessage(sessionID: id, data: data, end: end))
            case .window(let bytes):
                try await self.send(SandboxStreamWindowMessage(sessionID: id, bytes: bytes))
            }
        }
        streams[id] = stream
        try await send(SandboxStreamOpenedMessage(sessionID: id, window: SandboxStreamLimits.window))
        Task {
            var reason = SandboxStreamCloseReason.finished
            do {
                try await serve(stream)
                try await stream.endWriting()
                while try await stream.read() != nil {}
            } catch {
                reason = .failed
            }
            await finish(id, reason)
        }
    }

    private func finish(_ id: String, _ reason: SandboxStreamCloseReason) async {
        guard let stream = streams.removeValue(forKey: id) else { return }
        await stream.close()
        try? await send(SandboxStreamCloseMessage(sessionID: id, reason: reason))
    }
}
