import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Sandbox stream sessions", .timeLimit(.minutes(1)))
struct SandboxStreamSessionsTests {
    /// What the agent sent to the control plane.
    private actor Outbox {
        private(set) var messages: [any WebSocketMessage] = []
        private var waiters: [(@Sendable ([any WebSocketMessage]) -> Bool, CheckedContinuation<Void, Never>)] = []

        func append(_ message: any WebSocketMessage) {
            messages.append(message)
            let ready = waiters.filter { $0.0(messages) }
            waiters.removeAll { $0.0(messages) }
            for waiter in ready { waiter.1.resume() }
        }

        func wait(until condition: @escaping @Sendable ([any WebSocketMessage]) -> Bool) async {
            if condition(messages) { return }
            await withCheckedContinuation { waiters.append((condition, $0)) }
        }

        func waitForClose() async -> SandboxStreamCloseMessage {
            await wait { $0.last is SandboxStreamCloseMessage }
            return messages.last as! SandboxStreamCloseMessage
        }

        var data: Data {
            messages.reduce(into: Data()) { if let part = $1 as? SandboxStreamDataMessage { $0.append(part.data) } }
        }
    }

    /// A program in the guest, driven by the test.
    private actor Guest: GuestByteStream {
        private var toHost: [Result<Data?, any Error>] = []
        private var reader: CheckedContinuation<Void, Never>?
        private(set) var received = Data()
        private(set) var inputEnded = false
        private(set) var closed = false

        func send(_ next: Result<Data?, any Error>) {
            toHost.append(next)
            wake()
        }

        func read() async throws -> Data? {
            while toHost.isEmpty {
                if closed { throw GuestControlError.malformedResponse("closed") }
                await withCheckedContinuation { reader = $0 }
            }
            return try toHost.removeFirst().get()
        }

        func write(_ data: Data) { received.append(data) }
        func endWriting() { inputEnded = true }
        func close() {
            closed = true
            wake()
        }

        private func wake() {
            reader?.resume()
            reader = nil
        }
    }

    private actor StreamRuntime: SandboxStreamOpener {
        private let connect: @Sendable (SandboxStreamTarget) throws -> Guest
        private var streams: [String: Guest] = [:]

        init(_ connect: @escaping @Sendable (SandboxStreamTarget) throws -> Guest) { self.connect = connect }

        func openStream(
            sandboxId: String, sessionId: String, target: SandboxStreamTarget
        ) throws -> any GuestByteStream {
            let guest = try connect(target)
            streams[sessionId] = guest
            return guest
        }

        func closeStream(sessionId: String) async { await streams.removeValue(forKey: sessionId)?.close() }
    }

    private func open(_ guest: Guest, window: Int = 1 << 20) async -> (SandboxStreamSessions, Outbox) {
        let outbox = Outbox()
        let sessions = SandboxStreamSessions(logger: Logger(label: "test")) { await outbox.append($0) }
        await sessions.open(
            SandboxStreamOpenMessage(sessionID: "s", sandboxID: "box", target: .port(80), window: window),
            runtime: StreamRuntime { target in
                #expect(target == .port(80))
                return guest
            })
        return (sessions, outbox)
    }

    @Test("bytes and both ends are carried, and the stream then reports that it finished")
    func carriesBothWays() async throws {
        let guest = Guest()
        let (sessions, outbox) = await open(guest)
        await outbox.wait { $0.first is SandboxStreamOpenedMessage }
        await sessions.receive(SandboxStreamDataMessage(sessionID: "s", data: Data("question".utf8), end: true))
        await guest.send(.success(Data("answer".utf8)))
        await guest.send(.success(nil))
        let close = await outbox.waitForClose()
        #expect(close.reason == .finished)
        #expect(await outbox.data == Data("answer".utf8))
        #expect(await guest.received == Data("question".utf8))
        #expect(await guest.inputEnded)
        #expect(await guest.closed)
        #expect(await sessions.openCount == 0)
    }

    @Test("a guest that was cut off never looks finished")
    func cutOff() async throws {
        let guest = Guest()
        let (sessions, outbox) = await open(guest)
        await guest.send(.success(Data("half an ans".utf8)))
        await guest.send(.failure(GuestControlError.malformedResponse("cut off")))
        let close = await outbox.waitForClose()
        #expect(close.reason == .failed)
        #expect(await sessions.openCount == 0)
    }

    @Test("a guest can send no more than the control plane has room for")
    func respectsWindow() async throws {
        let guest = Guest()
        let (sessions, outbox) = await open(guest, window: 5)
        await guest.send(.success(Data("0123456789".utf8)))
        await outbox.wait { $0.last is SandboxStreamDataMessage }
        #expect(await outbox.data == Data("01234".utf8))
        await sessions.receive(SandboxStreamWindowMessage(sessionID: "s", bytes: 100))
        await outbox.wait { ($0.last as? SandboxStreamDataMessage)?.data == Data("56789".utf8) }
        await sessions.closeAll()
    }

    @Test("a control plane that overruns the window loses the stream")
    func overrun() async throws {
        let guest = Guest()
        let (sessions, outbox) = await open(guest)
        await outbox.wait { $0.first is SandboxStreamOpenedMessage }
        await sessions.receive(
            SandboxStreamDataMessage(sessionID: "s", data: Data(count: SandboxStreamLimits.window + 1)))
        #expect(await outbox.waitForClose().reason == .failed)
        #expect(await guest.closed)
    }

    @Test("a cancelled stream closes the guest's end and is not answered")
    func cancelled() async throws {
        let guest = Guest()
        let (sessions, outbox) = await open(guest)
        await outbox.wait { $0.first is SandboxStreamOpenedMessage }
        await sessions.close(SandboxStreamCloseMessage(sessionID: "s", reason: .cancelled))
        #expect(await guest.closed)
        #expect(await sessions.openCount == 0)
        // Messages still on their way are ignored.
        await sessions.receive(SandboxStreamDataMessage(sessionID: "s", data: Data([1])))
        #expect(await outbox.messages.count == 1)
    }

    @Test("the reason a stream did not open reaches the control plane")
    func refusals() async throws {
        let cases: [(any Error, SandboxStreamCloseReason)] = [
            (SandboxStreamError(.refused, "nobody home"), .refused),
            (SandboxStreamError(.unsupported), .unsupported),
            (SandboxRuntimeError.sandboxNotFound("box"), .unavailable),
            (GuestControlError.timeout, .failed),
        ]
        for (error, reason) in cases {
            let outbox = Outbox()
            let sessions = SandboxStreamSessions(logger: Logger(label: "test")) { await outbox.append($0) }
            await sessions.open(
                SandboxStreamOpenMessage(sessionID: "s", sandboxID: "box", target: .port(80), window: 10),
                runtime: StreamRuntime { _ in throw error })
            let close = await outbox.waitForClose()
            #expect(close.reason == reason)
            #expect(close.detail == error.localizedDescription)
        }
    }

    @Test("a mock sandbox answers on its ports until it stops")
    func mockSandbox() async throws {
        let runtime = MockSandboxRuntime(logger: Logger(label: "test"), bootDelay: .zero, shutdownDelay: .zero)
        await #expect(throws: SandboxRuntimeError.self) {
            _ = try await runtime.openStream(sandboxId: "box", sessionId: "s", target: .port(80))
        }
        try await runtime.createSandbox(
            sandboxId: "box", spec: SandboxSpec(image: "worker", cpus: 1, memoryBytes: 256 * 1024 * 1024),
            registryCredential: nil, networkAttachments: [])
        try await runtime.bootSandbox(sandboxId: "box")
        while try await runtime.getSandboxStatus(sandboxId: "box") != .running { await Task.yield() }

        let stream = try await runtime.openStream(sandboxId: "box", sessionId: "s", target: .port(80))
        try await stream.write(Data("GET / HTTP/1.1\r\n\r\n".utf8))
        let answer = try #require(try await stream.read())
        #expect(String(decoding: answer, as: UTF8.self).hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(try await stream.read() == nil)

        let upload = try await runtime.openStream(
            sandboxId: "box", sessionId: "up", target: .writeFiles(path: "/f", archive: false, mode: 0o600))
        try await upload.write(Data("contents".utf8))
        try await upload.endWriting()
        let stored = try #require(try await upload.read())
        #expect(SandboxFileTransferReply(line: stored) == .stored(entries: 1))
        let download = try await runtime.openStream(
            sandboxId: "box", sessionId: "down", target: .readFiles(path: "/f"))
        let content = try #require(try await download.read())
        #expect(SandboxFileTransferReply(line: content) == .content(isArchive: false, size: 8, mode: 0o600))
        #expect(try await download.read() == Data("contents".utf8))
        #expect(try await download.read() == nil)

        let idle = try await runtime.openStream(sandboxId: "box", sessionId: "idle", target: .port(80))
        async let ended = idle.read()
        try await runtime.shutdownSandbox(sandboxId: "box")
        #expect(try await ended == nil)
    }
}

@Suite("Guest stream chunks")
struct GuestStreamChunkTests {
    @Test("the framing matches the guest's")
    func shape() {
        #expect(GuestStreamChunk.encode(Data("hi".utf8)) == Data([0, 0, 0, 2]) + Data("hi".utf8))
        #expect(GuestStreamChunk.encode(Data()).isEmpty)
        #expect(GuestStreamChunk.end == Data([0, 0, 0, 0]))
    }

    @Test("bytes survive being split anywhere", arguments: [1, 2, 3, 5, 7, 64])
    func splits(size: Int) {
        let parts = [Data("one".utf8), Data(repeating: 9, count: 300), Data("three".utf8)]
        let wire = parts.reduce(Data()) { $0 + GuestStreamChunk.encode($1) } + GuestStreamChunk.end
        var decoder = GuestStreamChunk.Decoder()
        var output = Data()
        var rest = wire[...]
        while !rest.isEmpty {
            #expect(!decoder.ended)
            output.append(decoder.decode(Data(rest.prefix(size))))
            rest = rest.dropFirst(size)
        }
        #expect(decoder.ended)
        #expect(output == parts.reduce(Data(), +))
    }

    @Test("the guest's probes are not part of the stream, nor is anything after its end")
    func probes() {
        let probe = Data([255, 255, 255, 255])
        var decoder = GuestStreamChunk.Decoder()
        #expect(decoder.decode(probe + GuestStreamChunk.encode(Data("hi".utf8)) + probe) == Data("hi".utf8))
        #expect(!decoder.ended)
        #expect(decoder.decode(GuestStreamChunk.end + probe).isEmpty)
        #expect(decoder.ended)
        #expect(decoder.decode(probe).isEmpty)
    }

    @Test("a huge claimed length reserves nothing")
    func hugeLength() {
        var decoder = GuestStreamChunk.Decoder()
        #expect(decoder.decode(Data([255, 255, 255, 254, 1])) == Data([1]))
        #expect(!decoder.ended)
    }

    @Test("port requests and answers match the guest's contract")
    func portMessages() throws {
        let line = GuestControlProtocol.Request.connectPort(3000, sessionId: nil).encodedLine()
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(object["type"] as? String == "connect_port")
        #expect(object["port"] as? Int == 3000)
        #expect(object.count == 2)
        #expect(
            try GuestControlProtocol.Response.decode(line: #"{"type":"port_connected","nonce":"n"}"#)
                == .portConnected(nonce: "n"))
        #expect(
            try GuestControlProtocol.Response.decode(
                line: #"{"type":"port_unavailable","nonce":"n","reason":"refused","message":"m"}"#)
                == .portUnavailable(nonce: "n", reason: .refused, message: "m"))
        #expect(throws: GuestControlError.self) {
            try GuestControlProtocol.Response.decode(
                line: #"{"type":"port_unavailable","nonce":"n","reason":"else","message":"m"}"#)
        }
    }

    @Test("file requests and answers match the guest's contract")
    func fileMessages() throws {
        let write = GuestControlProtocol.Request.writeFiles(
            path: "/a", archive: true, mode: nil, sessionId: nil
        ).encodedLine()
        let writeObject = try JSONSerialization.jsonObject(with: write) as? [String: String]
        #expect(writeObject == ["type": "write_files", "path": "/a", "format": "tar"])
        let read = GuestControlProtocol.Request.readFiles(path: "/a", sessionId: nil).encodedLine()
        let readObject = try JSONSerialization.jsonObject(with: read) as? [String: String]
        #expect(readObject == ["type": "read_files", "path": "/a"])
        #expect(
            try GuestControlProtocol.Response.decode(line: #"{"type":"transfer_started","nonce":"n"}"#)
                == .transferStarted(nonce: "n"))
    }
}
