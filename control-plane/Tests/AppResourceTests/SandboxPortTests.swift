import AppTestSupport
import Fluent
import Foundation
import NIOCore
import StratoShared
import Testing
import Vapor

@testable import App

@Suite("Sandbox ports", .serialized, .postgresFixture)
struct SandboxPortTests {
    private static let echo: SimulatedServer = { stream in
        while let data = try await stream.read() { try await stream.write(data) }
    }

    @Test("Bytes reach the port and come back, and each direction ends on its own")
    func roundTrip() async throws {
        try await SandboxStreamFixture.run(
            servers: [
                // Answers only once the client has sent everything.
                8080: { stream in
                    var count = 0
                    while let data = try await stream.read() { count += data.count }
                    try await stream.write(Data("got \(count) bytes".utf8))
                }
            ]
        ) { fixture in
            let client = try await PortClient.connect(fixture, port: 8080)
            let sent = Data(repeating: 7, count: 3_000_000)
            try await client.bytes.write(sent)
            try await client.bytes.endWriting()
            #expect(try await client.readAll() == Data("got 3000000 bytes".utf8))
            try await expectEventually { await fixture.app.sandboxStreams.openStreams == 0 }
        }
    }

    @Test("A client that stops reading stops the sandbox, not the control plane's memory")
    func slowReader() async throws {
        let written = Counter()
        try await SandboxStreamFixture.run(
            servers: [
                8080: { stream in
                    for _ in 0..<200 {
                        try await stream.write(Data(repeating: 1, count: 32 * 1024))
                        await written.add(32 * 1024)
                    }
                }
            ]
        ) { fixture in
            let client = try await PortClient.connect(fixture, port: 8080)
            try await Task.sleep(for: .milliseconds(500))
            // At most one window at each of the three ends.
            #expect(await written.value <= 3 * SandboxStreamLimits.window)
            #expect(try await client.readAll().count == 200 * 32 * 1024)
        }
    }

    @Test("Nothing listening on the port is reported as refused")
    func refused() async throws {
        try await SandboxStreamFixture.run(servers: [:]) { fixture in
            await #expect(throws: PortClient.Refused(reason: .refused)) {
                _ = try await PortClient.connect(fixture, port: 81)
            }
            #expect(await fixture.app.sandboxStreams.openStreams == 0)
        }
    }

    @Test("A stopped sandbox and an agent without stream support are told apart")
    func unreachable() async throws {
        try await SandboxStreamFixture.run(servers: [8080: Self.echo], capabilities: []) { fixture in
            await #expect(throws: PortClient.Refused(reason: .unsupported)) {
                _ = try await PortClient.connect(fixture, port: 8080)
            }
            fixture.sandbox.setStatus(.stopped)
            try await fixture.sandbox.save(on: fixture.app.db)
            await #expect(throws: PortClient.Refused(reason: .unavailable)) {
                _ = try await PortClient.connect(fixture, port: 8080)
            }
        }
    }

    @Test("Closing the client closes the connection in the sandbox")
    func clientLeaves() async throws {
        try await SandboxStreamFixture.run(servers: [8080: Self.echo]) { fixture in
            let client = try await PortClient.connect(fixture, port: 8080)
            try await client.bytes.write(Data("hi".utf8))
            #expect(try await client.bytes.read() == Data("hi".utf8))
            #expect(await fixture.agent.openStreams == 1)
            try await client.websocket.close()
            try await expectEventually { await fixture.agent.openStreams == 0 }
            #expect(await fixture.app.sandboxStreams.openStreams == 0)
        }
    }

    @Test("A client that leaves is noticed while the server takes nothing it sent")
    func clientLeavesStalledServer() async throws {
        let stalled: SimulatedServer = { _ in try await Task.sleep(for: .seconds(60)) }
        try await SandboxStreamFixture.run(servers: [8080: stalled]) { fixture in
            let client = try await PortClient.connect(fixture, port: 8080)
            // More than the sandbox takes, so that the control plane has to wait.
            try await client.bytes.write(Data(repeating: 1, count: 2 * SandboxStreamLimits.window))
            #expect(await fixture.app.sandboxStreams.openStreams == 1)
            try await client.websocket.close()
            try await expectEventually { await fixture.app.sandboxStreams.openStreams == 0 }
        }
    }

    @Test("An open connection ends when its caller loses access")
    func lostAccess() async throws {
        try await SandboxStreamFixture.run(servers: [8080: Self.echo]) { fixture in
            fixture.app.openSessionCheckInterval = .milliseconds(100)
            let client = try await PortClient.connect(fixture, port: 8080)
            try await Task.sleep(for: .milliseconds(500))
            try await client.bytes.write(Data("hi".utf8))
            #expect(try await client.bytes.read() == Data("hi".utf8))

            fixture.admin.disabledAt = Date()
            try await fixture.admin.save(on: fixture.app.db)
            await #expect(throws: PortClient.Refused(reason: .failed)) { try await client.bytes.read() }
            try await expectEventually { await fixture.app.sandboxStreams.openStreams == 0 }
        }
    }

    @Test("Losing the agent cuts the connection off instead of ending it normally")
    func agentLeaves() async throws {
        try await SandboxStreamFixture.run(servers: [8080: Self.echo]) { fixture in
            let client = try await PortClient.connect(fixture, port: 8080)
            try await fixture.agent.disconnect()
            await #expect(throws: PortClient.Refused(reason: .failed)) { _ = try await client.bytes.read() }
            #expect(await fixture.app.sandboxStreams.openStreams == 0)
        }
    }

    @Test("An open connection keeps the sandbox from expiring as idle")
    func activity() async throws {
        try await SandboxStreamFixture.run(servers: [8080: Self.echo]) { fixture in
            let old = Date(timeIntervalSinceNow: -3600)
            fixture.sandbox.lastActiveAt = old
            try await fixture.sandbox.save(on: fixture.app.db)
            _ = try await PortClient.connect(fixture, port: 8080)
            let sandbox = try #require(try await Sandbox.find(fixture.sandbox.id, on: fixture.app.db))
            #expect(try #require(sandbox.lastActiveAt).timeIntervalSinceNow > -60)
        }
    }

    @Test("Connecting needs the permission to run commands in the sandbox")
    func authorization() async throws {
        try await SandboxStreamFixture.run(servers: [8080: Self.echo]) { fixture in
            let viewer = try await fixture.builder.createUser(username: "viewer", email: "viewer@example.com")
            try await fixture.builder.addUserToOrganization(
                user: viewer, organization: fixture.organization, role: "viewer")
            let viewerKey = try await viewer.generateAPIKey(on: fixture.app.db)
            let id = try fixture.sandboxID()

            let expected: [(path: String, key: String?, status: HTTPResponseStatus)] = [
                ("8080", nil, .unauthorized), ("8080", viewerKey, .forbidden),
                ("0", fixture.apiKey, .badRequest), ("65536", fixture.apiKey, .badRequest),
                ("8080", fixture.apiKey, .upgradeRequired),
            ]
            for (port, key, status) in expected {
                let response = try await fixture.app.client.get(
                    URI(string: "\(fixture.baseURL)/api/sandboxes/\(id)/ports/\(port)/connect")
                ) { request in
                    if let key { request.headers.bearerAuthorization = .init(token: key) }
                }
                #expect(response.status == status, "port \(port)")
            }
        }
    }
}

private actor Counter {
    private(set) var value = 0
    func add(_ count: Int) { value += count }
}

func expectEventually(
    _ condition: () async throws -> Bool, sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    for _ in 0..<500 {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("The condition did not become true in time", sourceLocation: sourceLocation)
}

/// A client of the port WebSocket, as the CLI is.
private struct PortClient {
    struct Refused: Error, Equatable { let reason: SandboxPortFailure }

    let websocket: WebSocket
    let bytes: FlowControlledStream

    func readAll() async throws -> Data {
        var all = Data()
        while let data = try await bytes.read() { all.append(data) }
        return all
    }

    static func connect(_ fixture: SandboxStreamFixture, port: Int) async throws -> PortClient {
        enum Received { case binary(Data), text(String) }
        let (frames, queue) = AsyncStream.makeStream(of: Received.self)
        let url =
            "\(fixture.baseURL.replacing("http:", with: "ws:"))/api/sandboxes/\(try fixture.sandboxID())"
            + "/ports/\(port)/connect"
        let websocket = try await withCheckedThrowingContinuation { continuation in
            WebSocket.connect(
                to: url, headers: ["Authorization": "Bearer \(fixture.apiKey)"],
                configuration: .init(maxFrameSize: 1 << 16), on: fixture.app.eventLoopGroup
            ) { websocket in
                websocket.onBinary { _, buffer in queue.yield(.binary(Data(buffer.readableBytesView))) }
                websocket.onText { _, text in queue.yield(.text(text)) }
                websocket.onClose.whenComplete { _ in queue.finish() }
                continuation.resume(returning: websocket)
            }.whenFailure { continuation.resume(throwing: $0) }
        }
        let bytes = FlowControlledStream(window: SandboxStreamLimits.window) { frame in
            switch frame {
            case .data(let data, let end):
                if !data.isEmpty { try await websocket.send([UInt8](data)) }
                if end { try await websocket.send(SandboxPortFrame.end.text) }
            case .window(let count): try await websocket.send(SandboxPortFrame.window(count).text)
            }
        }
        try await websocket.send(SandboxPortFrame.window(SandboxStreamLimits.window).text)

        let (connected, didConnect) = AsyncThrowingStream.makeStream(of: Void.self)
        Task {
            for await frame in frames {
                switch frame {
                case .binary(let data): try await bytes.receive(data)
                case .text(let text):
                    switch try SandboxPortFrame(text: text) {
                    case .connected: didConnect.finish()
                    case .window(let count): try await bytes.receiveCredit(count)
                    case .end: try await bytes.receive(Data(), end: true)
                    case .error(let reason, _):
                        didConnect.finish(throwing: Refused(reason: reason))
                        await bytes.close(error: Refused(reason: reason))
                    }
                }
            }
            await bytes.close(error: Refused(reason: .failed))
        }
        for try await _ in connected {}
        return PortClient(websocket: websocket, bytes: bytes)
    }
}
