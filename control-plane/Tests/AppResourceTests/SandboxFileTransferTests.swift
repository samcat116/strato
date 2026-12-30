import AppTestSupport
import AsyncHTTPClient
import Crypto
import Fluent
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import StratoShared
import Testing
import Vapor

@testable import App

/// `PUT` and `GET /api/sandboxes/:id/files` (STR-314) over a real connection,
/// because how a transfer that breaks reaches the client is half of the point.
/// The stream to the sandbox is replaced by one to a closure in the test.
@Suite("Sandbox file transfer routes", .serialized, .postgresFixture)
struct SandboxFileTransferTests {
    // MARK: Uploads

    @Test("an upload arrives whole, and the answer describes it")
    func upload() async throws {
        try await withServer { server in
            let contents = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 / 251) })
            let received = NIOLockedValueBox<(SandboxStreamTarget?, Data)>((nil, Data()))
            server.sandbox { target, flow in
                let data = try await readAll(flow)
                received.withLockedValue { $0 = (target, data) }
                try await flow.reply(.stored(entries: target.writeFiles.archive ? 12 : 1))
            }

            var response = try await server.put("/work/a%20b&mode=755".path, contents)
            #expect(response.status == .ok)
            #expect(
                try await response.json(SandboxFileUploadResponse.self)
                    == SandboxFileUploadResponse(
                        path: "/work/a b", type: .file, sizeBytes: contents.count, sha256: sha256(contents), entries: 1)
            )
            #expect(received.withLockedValue { $0.1 } == contents)
            #expect(
                received.withLockedValue { $0.0 } == .writeFiles(path: "/work/a b", archive: false, mode: 0o755))

            response = try await server.put("/work".path, contents, type: "application/x-tar")
            let archive = try await response.json(SandboxFileUploadResponse.self)
            #expect(archive.type == .directory)
            #expect(archive.entries == 12)
            #expect(received.withLockedValue { $0.0 } == .writeFiles(path: "/work", archive: true))

            response = try await server.put("/empty".path, Data())
            #expect(try await response.json(SandboxFileUploadResponse.self).sizeBytes == 0)
            #expect(received.withLockedValue { $0.1.isEmpty })
        }
    }

    @Test("a refusal stops an upload that is still going")
    func refusedUpload() async throws {
        try await withServer { server in
            let failures: [(SandboxFileTransferReply.Failure, HTTPResponseStatus)] = [
                (.invalidPath, .badRequest), (.permissionDenied, .forbidden), (.conflict, .conflict),
                (.invalidArchive, .unprocessableEntity), (.noSpace, .insufficientStorage),
                (.unavailable, .serviceUnavailable), (.failed, .badGateway),
            ]
            for (failure, status) in failures {
                server.sandbox { _, flow in
                    _ = try await flow.read()
                    try await flow.reply(.failed(failure, "because"))
                    _ = try await readAll(flow)
                }
                // Chunked and endless: only the refusal can end this.
                let response = try await server.putForever("/f".path)
                #expect(response.status == status)
                #expect(try await response.text().contains("because"))
            }
        }
    }

    @Test("a client that disappears does not complete its upload", arguments: [true, false])
    func interruptedUpload(declaresLength: Bool) async throws {
        try await withServer { server in
            let (outcomes, outcome) = AsyncStream.makeStream(of: Bool.self)
            server.sandbox { _, flow in
                do {
                    _ = try await readAll(flow)
                    outcome.yield(true)
                } catch {
                    outcome.yield(false)
                }
            }
            let framing =
                declaresLength
                ? "Content-Length: 100000\r\n\r\npartial" : "Transfer-Encoding: chunked\r\n\r\n7\r\npartial\r\n"
            let head =
                "PUT \(server.url("/f".path).path) HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(server.token)\r\n"
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connect(host: "127.0.0.1", port: server.port).get()
            try await channel.writeAndFlush(ByteBuffer(string: head + framing))
            await server.waitForStream()
            try await channel.close()
            let completed = await outcomes.first { _ in true }
            #expect(completed == false)
        }
    }

    // MARK: Downloads

    @Test("a file and a directory come back as the sandbox sent them")
    func download() async throws {
        try await withServer { server in
            let contents = Data(repeating: 7, count: 1_000_000)
            server.sandbox { target, flow in
                let isArchive = target.readFiles.path == "/dir"
                try await flow.write(
                    SandboxFileTransferReply.content(
                        isArchive: isArchive, size: UInt64(contents.count), mode: 0o750
                    ).encodedLine() + contents)
                try await flow.endWriting()
                _ = try await readAll(flow)
            }
            let file = try await server.get("/file".path)
            #expect(file.status == .ok)
            #expect(file.headers.first(name: "Content-Length") == "1000000")
            #expect(file.headers.first(name: "Content-Type") == "application/octet-stream")
            #expect(file.headers.first(name: "X-File-Mode") == "0750")
            #expect(file.headers.first(name: "Content-Disposition") == "attachment")
            #expect(try await file.data() == contents)

            let directory = try await server.get("/dir".path)
            #expect(directory.headers.first(name: "Content-Type") == "application/x-tar")
            #expect(directory.headers.first(name: "Content-Length") == nil)
            #expect(try await directory.data() == contents)
        }
    }

    @Test("a download that breaks never looks complete", arguments: [true, false])
    func brokenDownload(isArchive: Bool) async throws {
        try await withServer { server in
            server.sandbox { _, flow in
                try await flow.write(
                    SandboxFileTransferReply.content(isArchive: isArchive, size: 20, mode: 0o644).encodedLine())
                try await flow.write(Data("half".utf8))
                try await Task.sleep(for: .milliseconds(50))
                throw SandboxStreamError(.failed)
            }
            let response = try await server.get("/f".path)
            #expect(response.status == .ok)
            await #expect(throws: (any Error).self) { try await response.data() }
        }
    }

    @Test("a file that hides its size has a length, unless it is long")
    func hiddenSize() async throws {
        try await withServer { server in
            let limit = SandboxFileTransfer.maxBytesToMeasure
            for count in [0, 5, limit, limit + 1, limit * 3] {
                let contents = Data(repeating: 7, count: count)
                server.sandbox { _, flow in
                    try await flow.write(
                        SandboxFileTransferReply.content(isArchive: false, size: nil, mode: 0o644).encodedLine())
                    if !contents.isEmpty { try await flow.write(contents) }
                    try await flow.endWriting()
                }
                let response = try await server.get("/proc/f".path)
                #expect(response.status == .ok)
                #expect(response.headers.first(name: "Content-Length") == (count <= limit ? "\(count)" : nil))
                #expect(try await response.data() == contents)
            }

            server.sandbox { _, flow in
                try await flow.write(
                    SandboxFileTransferReply.content(isArchive: false, size: nil, mode: 0o644).encodedLine())
                try await flow.write(Data("half".utf8))
                try await Task.sleep(for: .milliseconds(50))
                throw SandboxStreamError(.failed)
            }
            #expect(try await server.get("/proc/f".path).status == .badGateway)

            server.app.sandboxFileTransferLimits = .init(maxBytes: 1000)
            server.sandbox { _, flow in
                try await flow.write(
                    SandboxFileTransferReply.content(isArchive: false, size: nil, mode: 0o644).encodedLine())
                try await flow.write(Data(count: 1001))
                try await flow.endWriting()
            }
            #expect(try await server.get("/proc/f".path).status == .payloadTooLarge)
        }
    }

    @Test("an archive that breaks never gets its end, even if the sandbox sent one")
    func brokenArchiveEnd() async throws {
        try await withServer { server in
            let entries = Data(repeating: 7, count: 5000)
            server.sandbox { _, flow in
                try await flow.write(
                    SandboxFileTransferReply.content(isArchive: true, size: 5000, mode: 0o755).encodedLine())
                try await flow.write(entries)
                // In pieces, as it may arrive.
                for _ in 0..<4 { try await flow.write(Data(count: 256)) }
                try await Task.sleep(for: .milliseconds(50))
                throw SandboxStreamError(.failed)
            }
            let response = try await server.get("/dir".path)
            #expect(response.status == .ok)
            var received = Data()
            await #expect(throws: (any Error).self) {
                for try await buffer in response.body { received.append(contentsOf: buffer.readableBytesView) }
            }
            #expect(received == entries.prefix(received.count))
        }
    }

    @Test("what the sandbox can't send has a status and a reason")
    func refusedDownload() async throws {
        try await withServer { server in
            server.sandbox { _, flow in try await flow.reply(.failed(.notFound, "/f: no such file")) }
            let missing = try await server.get("/f".path)
            #expect(missing.status == .notFound)
            #expect(try await missing.text().contains("/f: no such file"))

            for nonsense in ["\n", "hello\n", String(repeating: "x", count: 100_000)] {
                server.sandbox { _, flow in
                    try await flow.write(Data(nonsense.utf8))
                    try await flow.endWriting()
                }
                #expect(try await server.get("/f".path).status == .badGateway)
            }

            server.app.openSandboxFileStream = { _, _ in throw SandboxStreamError(.unsupported) }
            #expect(try await server.get("/f".path).status == .notImplemented)
        }
    }

    // MARK: Limits

    @Test("size, idle and total limits are enforced")
    func limits() async throws {
        try await withServer { server in
            server.app.sandboxFileTransferLimits = .init(maxBytes: 1000)
            server.sandbox { _, flow in _ = try await readAll(flow) }
            #expect(try await server.put("/f".path, Data(count: 1001)).status == .payloadTooLarge)
            #expect(server.streams == 0)
            #expect(try await server.putForever("/f".path).status == .payloadTooLarge)

            server.sandbox { _, flow in
                try await flow.write(
                    SandboxFileTransferReply.content(isArchive: true, size: 1001, mode: 0).encodedLine())
            }
            #expect(try await server.get("/f".path).status == .payloadTooLarge)

            server.app.sandboxFileTransferLimits = .init(maxBytes: 1000, idle: .milliseconds(100))
            server.sandbox { _, flow in
                _ = try await flow.read(); try await Task.sleep(for: .seconds(20))
            }
            #expect(try await server.put("/f".path, Data(count: 10)).status == .gatewayTimeout)
            #expect(try await server.get("/f".path).status == .gatewayTimeout)

            server.app.sandboxFileTransferLimits = .init(maxBytes: .max, total: .milliseconds(200))
            server.sandbox { _, flow in
                try await flow.write(SandboxFileTransferReply.content(isArchive: true, size: 0, mode: 0).encodedLine())
                while true { try await flow.write(Data(count: 100)); try await Task.sleep(for: .milliseconds(10)) }
            }
            let endless = try await server.get("/f".path)
            await #expect(throws: (any Error).self) { try await endless.data() }
        }
    }

    @Test("a sandbox serves a bounded number of transfers, and an ended one makes room")
    func concurrency() async throws {
        let slots = SandboxFileTransferSlots()
        let sandbox = UUID()
        let taken = try (0..<SandboxFileTransferLimits.concurrentPerSandbox).map { _ in try slots.take(for: sandbox) }
        #expect(throws: Abort.self) { try slots.take(for: sandbox) }
        _ = try slots.take(for: UUID())
        taken[0].release()
        taken[0].release()
        _ = try slots.take(for: sandbox)
        #expect(throws: Abort.self) { try slots.take(for: sandbox) }
    }

    // MARK: Who and when

    @Test("bad requests are refused before the sandbox is reached")
    func validation() async throws {
        try await withServer { server in
            server.sandbox { _, _ in }
            for query in ["", "?path=", "?path=relative", "?path=/a%00b", "?path=/a&mode=9", "?path=/a&mode=1777"] {
                #expect(try await server.put(query, Data()).status == .badRequest, "\(query)")
            }
            let archiveWithMode = try await server.put("/a&mode=755".path, Data(), type: "application/x-tar")
            #expect(archiveWithMode.status == .badRequest)
            #expect(try await server.get("?path=relative").status == .badRequest)
            #expect(server.streams == 0)
        }
    }

    @Test("a sandbox that is on its way up asks the client to retry, and a suspended one is woken")
    func readiness() async throws {
        try await withServer { server in
            server.sandbox { _, _ in }
            func expect(_ status: HTTPResponseStatus, retry: Bool) async throws {
                for response in [try await server.get("/f".path), try await server.put("/f".path, Data("x".utf8))] {
                    #expect(response.status == status)
                    #expect((response.headers.first(name: "Retry-After") != nil) == retry)
                }
            }
            let sandbox = server.sandbox
            sandbox.generation += 1
            try await sandbox.save(on: server.app.db)
            try await expect(.serviceUnavailable, retry: true)

            sandbox.failedGeneration = sandbox.generation
            try await sandbox.save(on: server.app.db)
            try await expect(.conflict, retry: false)

            sandbox.failedGeneration = nil
            sandbox.observedGeneration = sandbox.generation
            sandbox.status = .stopped
            sandbox.desiredStatus = .stopped
            try await sandbox.save(on: server.app.db)
            try await expect(.conflict, retry: false)

            // Without an agent the wake fails at once, and the sandbox is
            // suspended again.
            sandbox.hypervisorId = try await TestDataBuilder(db: server.app.db).registerAgent(
                on: server.app, named: "files-agent", hostname: "files-agent",
                hypervisors: [HypervisorSupport(type: .qemu, available: true, accelerated: true)],
                sandboxCapable: true)
            sandbox.status = .suspended
            sandbox.desiredStatus = .suspended
            try await sandbox.save(on: server.app.db)
            #expect(try await server.get("/f".path).status == .serviceUnavailable)
            let woken = try #require(try await Sandbox.find(sandbox.id, on: server.app.db))
            #expect(woken.desiredStatus == .running)
            #expect(woken.generation > sandbox.generation)
            try await expect(.serviceUnavailable, retry: true)
            let again = try #require(try await Sandbox.find(sandbox.id, on: server.app.db))
            #expect(again.generation == woken.generation, "a sandbox that is waking must not be woken again")
            #expect(server.streams == 0)
        }
    }

    @Test("reading files takes the permission to run commands")
    func permission() async throws {
        try await withServer { server in
            server.sandbox { _, _ in }
            let builder = TestDataBuilder(db: server.app.db)
            let viewer = try await builder.createUser(
                username: "fileviewer", email: "fileviewer@example.com", displayName: "Viewer", isSystemAdmin: false)
            try await builder.addUserToOrganization(user: viewer, organization: server.organization, role: "viewer")
            let token = try await viewer.generateAPIKey(on: server.app.db)
            #expect(try await server.get("/f".path, token: token).status == .forbidden)
            #expect(try await server.put("/f".path, Data(), token: token).status == .forbidden)
            #expect(server.streams == 0)
        }
    }
}

@Suite("Sandbox file transfers through an agent", .serialized, .postgresFixture)
struct SandboxFileAgentTests {
    private static func files(_ target: SandboxStreamTarget, _ stream: FlowControlledStream) async throws {
        switch target.kind {
        case .writeFiles:
            _ = try await readAll(stream)
            try await stream.write(SandboxFileTransferReply.stored(entries: 1).encodedLine())
        default:
            let contents = Data(repeating: 9, count: 2_000_000)
            try await stream.write(
                SandboxFileTransferReply.content(isArchive: false, size: UInt64(contents.count), mode: 0o644)
                    .encodedLine() + contents)
        }
    }

    private func transfer(_ method: HTTPMethod, _ fixture: SandboxStreamFixture) async throws -> HTTPClientResponse {
        var request = HTTPClientRequest(
            url: "\(fixture.baseURL)/api/sandboxes/\(try fixture.sandboxID())/files?path=/f")
        request.method = method
        request.headers.bearerAuthorization = BearerAuthorization(token: fixture.apiKey)
        if method == .PUT { request.body = .bytes(ByteBuffer(repeating: 3, count: 2_000_000)) }
        return try await fixture.app.http.client.shared.execute(request, timeout: .seconds(20))
    }

    @Test("files cross the agent's connection, and the stream is given up afterwards")
    func roundTrip() async throws {
        try await SandboxStreamFixture.run(
            servers: [:], files: Self.files,
            capabilities: [AgentProtocolCompatibility.sandboxStreams, AgentProtocolCompatibility.sandboxFiles]
        ) { fixture in
            let stored = try await transfer(.PUT, fixture)
            #expect(try await stored.json(SandboxFileUploadResponse.self).sizeBytes == 2_000_000)
            let file = try await transfer(.GET, fixture)
            #expect(try await file.data() == Data(repeating: 9, count: 2_000_000))
            try await expectEventually { await fixture.app.sandboxStreams.openStreams == 0 }
            try await expectEventually { await fixture.agent.openStreams == 0 }
        }
    }

    @Test("asking only for a file's headers gives the stream up too")
    func headersOnly() async throws {
        try await SandboxStreamFixture.run(
            servers: [:], files: Self.files,
            capabilities: [AgentProtocolCompatibility.sandboxStreams, AgentProtocolCompatibility.sandboxFiles]
        ) { fixture in
            // More often than the sandbox serves transfers at once.
            for _ in 0..<(SandboxFileTransferLimits.concurrentPerSandbox + 1) {
                let response = try await transfer(.HEAD, fixture)
                #expect(response.status == .ok)
                #expect(response.headers.first(name: "X-File-Mode") != nil)
            }
            try await expectEventually { await fixture.app.sandboxStreams.openStreams == 0 }
            try await expectEventually { await fixture.agent.openStreams == 0 }
        }
    }

    @Test("an agent that only knows ports is not asked for files")
    func olderAgent() async throws {
        try await SandboxStreamFixture.run(servers: [:], files: Self.files) { fixture in
            for method in [HTTPMethod.GET, .PUT] {
                let response = try await transfer(method, fixture)
                #expect(response.status == .notImplemented)
            }
        }
    }
}

// MARK: - Harness

extension String {
    /// The query for a path that is already encoded.
    fileprivate var path: String { "?path=" + self }
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func readAll(_ flow: FlowControlledStream) async throws -> Data {
    var data = Data()
    while let next = try await flow.read() { data.append(next) }
    return data
}

extension FlowControlledStream {
    fileprivate func reply(_ reply: SandboxFileTransferReply) async throws {
        try await write(reply.encodedLine())
        try await endWriting()
    }
}

extension HTTPClientResponse {
    fileprivate func data() async throws -> Data { Data(buffer: try await body.collect(upTo: 10_000_000)) }
    fileprivate func text() async throws -> String { String(decoding: try await data(), as: UTF8.self) }
    fileprivate func json<T: Decodable>(_ type: T.Type) async throws -> T {
        try JSONDecoder().decode(type, from: try await data())
    }
}

/// The control plane's end of a stream whose other end is in the same process.
private struct LocalStream: SandboxByteStream {
    let near: FlowControlledStream
    let far: FlowControlledStream

    init() {
        let ends = NIOLockedValueBox<(near: FlowControlledStream, far: FlowControlledStream)?>(nil)
        func end(sendingTo peer: @escaping @Sendable () -> FlowControlledStream) -> FlowControlledStream {
            FlowControlledStream(window: SandboxStreamLimits.window, credit: SandboxStreamLimits.window) { frame in
                switch frame {
                case .data(let data, let end): try await peer().receive(data, end: end)
                case .window(let bytes): try await peer().receiveCredit(bytes)
                }
            }
        }
        near = end { ends.withLockedValue { $0!.far } }
        far = end { ends.withLockedValue { $0!.near } }
        ends.withLockedValue { [near, far] in $0 = (near, far) }
    }

    func read() async throws -> Data? { try await near.read() }
    func write(_ data: Data) async throws { try await near.write(data) }
    func endWriting() async throws { try await near.endWriting() }
    func close() async {
        await near.close(error: SandboxStreamError(.cancelled))
        await far.close(error: SandboxStreamError(.cancelled))
    }
}

private struct Server: Sendable {
    let app: Application
    let port: Int
    let organization: Organization
    let sandbox: Sandbox
    let token: String
    private let opened = NIOLockedValueBox(0)

    init(app: Application, port: Int, organization: Organization, sandbox: Sandbox, token: String) {
        self.app = app
        self.port = port
        self.organization = organization
        self.sandbox = sandbox
        self.token = token
    }

    var streams: Int { opened.withLockedValue { $0 } }

    /// What the sandbox does with a stream. An error cuts the stream off.
    func sandbox(_ serve: @escaping @Sendable (SandboxStreamTarget, FlowControlledStream) async throws -> Void) {
        app.openSandboxFileStream = { [opened] _, target in
            opened.withLockedValue { $0 += 1 }
            let stream = LocalStream()
            Task {
                do { try await serve(target, stream.far) } catch { await stream.near.close(error: error) }
            }
            return stream
        }
    }

    func waitForStream() async {
        while streams == 0 { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func url(_ query: String) -> (full: String, path: String) {
        let path = "/api/sandboxes/\(sandbox.id!.uuidString)/files\(query)"
        return ("http://127.0.0.1:\(port)\(path)", path)
    }

    private func execute(
        _ method: HTTPMethod, _ query: String, token: String?, type: String?, body: HTTPClientRequest.Body?
    ) async throws -> HTTPClientResponse {
        var request = HTTPClientRequest(url: url(query).full)
        request.method = method
        request.headers.bearerAuthorization = BearerAuthorization(token: token ?? self.token)
        if let type { request.headers.replaceOrAdd(name: "Content-Type", value: type) }
        request.body = body
        return try await app.http.client.shared.execute(request, timeout: .seconds(20))
    }

    func get(_ query: String, token: String? = nil) async throws -> HTTPClientResponse {
        try await execute(.GET, query, token: token, type: nil, body: nil)
    }

    func put(
        _ query: String, _ body: Data, type: String? = nil, token: String? = nil
    ) async throws -> HTTPClientResponse {
        try await execute(.PUT, query, token: token, type: type, body: .bytes(ByteBuffer(data: body)))
    }

    func putForever(_ query: String) async throws -> HTTPClientResponse {
        let zeros = AsyncStream<ByteBuffer> { () async -> ByteBuffer? in
            try? await Task.sleep(for: .milliseconds(1))
            return Task.isCancelled ? nil : ByteBuffer(repeating: 0, count: 1024)
        }
        return try await execute(.PUT, query, token: nil, type: nil, body: .stream(zeros, length: .unknown))
    }
}

/// Requests being handled. A client that hangs up does not end them at once, and
/// one that outlives the app crashes the test process.
private final class RequestCounter: AsyncMiddleware {
    private let count = NIOLockedValueBox(0)

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        count.withLockedValue { $0 += 1 }
        defer { count.withLockedValue { $0 -= 1 } }
        return try await next.respond(to: request)
    }

    func waitUntilIdle() async {
        for _ in 0..<1000 where count.withLockedValue({ $0 }) > 0 { try? await Task.sleep(for: .milliseconds(10)) }
    }
}

private func withServer(_ test: (Server) async throws -> Void) async throws {
    try await withTestApp { app in
        let builder = TestDataBuilder(db: app.db)
        let user = try await builder.createUser(
            username: "files", email: "files@example.com", displayName: "Files", isSystemAdmin: false)
        let organization = try await builder.createOrganization(name: "Files")
        try await builder.addUserToOrganization(user: user, organization: organization, role: "admin")
        user.currentOrganizationId = organization.id
        try await user.save(on: app.db)
        let project = try await builder.createProject(name: "Files", description: "", organization: organization)
        let sandbox = try await builder.createSandbox(name: "files", project: project)
        sandbox.status = .running
        sandbox.desiredStatus = .running
        sandbox.observedGeneration = sandbox.generation
        try await sandbox.save(on: app.db)
        let token = try await user.generateAPIKey(on: app.db)

        let requests = RequestCounter()
        app.middleware.use(requests, at: .beginning)
        try await app.server.start(address: .hostname("127.0.0.1", port: 0))
        do {
            let port = try #require(app.http.server.shared.localAddress?.port)
            try await test(
                Server(app: app, port: port, organization: organization, sandbox: sandbox, token: token))
        } catch {
            await requests.waitUntilIdle()
            await app.server.shutdown()
            throw error
        }
        await requests.waitUntilIdle()
        await app.server.shutdown()
    }
}
