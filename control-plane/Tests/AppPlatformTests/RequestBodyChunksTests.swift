import AsyncHTTPClient
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import Testing
import Vapor

@testable import App

@Suite("Streamed request bodies")
struct RequestBodyChunksTests {
    @Test("a reader that goes while it asks for more ends the upload, in either order")
    func readerGoes() async throws {
        let eventLoop = MultiThreadedEventLoopGroup.singleton.next()
        for asksFirst in [true, false] {
            let demand = RequestBodyDemand()
            let more = demand.next(on: eventLoop)
            if asksFirst { demand.produceMore() }
            demand.didTerminate()
            if !asksFirst { demand.produceMore() }

            if asksFirst {
                try await more.get()
            } else {
                await #expect(throws: CancellationError.self) { try await more.get() }
            }
            await #expect(throws: CancellationError.self) { try await demand.next(on: eventLoop).get() }
            demand.produceMore()
            demand.didTerminate()
        }
    }

    @Test("a reader that asks before the client is told to wait gets more at once")
    func readerIsEarly() async throws {
        let eventLoop = MultiThreadedEventLoopGroup.singleton.next()
        let demand = RequestBodyDemand()
        demand.produceMore()
        try await demand.next(on: eventLoop).get()

        let more = demand.next(on: eventLoop)
        let isDone = NIOLockedValueBox(false)
        more.whenComplete { _ in isDone.withLockedValue { $0 = true } }
        #expect(!isDone.withLockedValue { $0 })
        demand.produceMore()
        try await more.get()
    }

    @Test("a body arrives whole and in order when its reader is slow")
    func slowReader() async throws {
        let app = try await Application.make(.testing)
        app.on(.PUT, "upload", body: .stream) { request in
            var received = ByteBuffer()
            for try await var chunk in request.bodyChunks {
                received.writeBuffer(&chunk)
                await Task.yield()
            }
            return Response(body: .init(buffer: received))
        }
        do {
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            for size in [0, 1, 500_000] {
                let sent = ByteBuffer(bytes: (0..<size).map { UInt8(truncatingIfNeeded: $0 / 251) })
                for isChunked in [true, false] {
                    var request = HTTPClientRequest(url: "http://127.0.0.1:\(port)/upload")
                    request.method = .PUT
                    request.body = isChunked ? .stream(chunks(of: sent), length: .unknown) : .bytes(sent)
                    let response = try await HTTPClient.shared.execute(request, timeout: .seconds(60))
                    #expect(response.status == .ok)
                    #expect(try await response.body.collect(upTo: size + 1) == sent)
                }
            }
        } catch {
            await app.server.shutdown()
            try await app.asyncShutdown()
            throw error
        }
        await app.server.shutdown()
        try await app.asyncShutdown()
    }

    private func chunks(of buffer: ByteBuffer) -> AsyncStream<ByteBuffer> {
        AsyncStream { continuation in
            var rest = buffer
            while let chunk = rest.readSlice(length: Swift.min(rest.readableBytes, 1000)), chunk.readableBytes > 0 {
                continuation.yield(chunk)
            }
            continuation.finish()
        }
    }
}
