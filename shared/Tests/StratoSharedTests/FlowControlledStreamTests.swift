import Foundation
import Testing

@testable import StratoShared

@Suite("Flow-controlled stream", .timeLimit(.minutes(1)))
struct FlowControlledStreamTests {
    /// Frames an end wanted to send, in order.
    private actor Sent {
        private(set) var frames: [FlowControlledStream.Frame] = []
        private var waiters: [(count: Int, CheckedContinuation<Void, Never>)] = []

        func append(_ frame: FlowControlledStream.Frame) {
            frames.append(frame)
            for waiter in waiters where frames.count >= waiter.count { waiter.1.resume() }
            waiters.removeAll { frames.count >= $0.count }
        }

        func wait(for count: Int) async {
            guard frames.count < count else { return }
            await withCheckedContinuation { waiters.append((count, $0)) }
        }

        var data: Data {
            frames.reduce(into: Data()) { if case .data(let bytes, _) = $1 { $0.append(bytes) } }
        }
    }

    @Test("a writer sends no more than the peer allowed, and goes on when it allows more")
    func writerWaitsForCredit() async throws {
        let sent = Sent()
        let stream = FlowControlledStream(window: 100, credit: 10, maxDataBytes: 6) { await sent.append($0) }
        let bytes = Data(0..<25)
        let writing = Task { try await stream.write(bytes) }
        await sent.wait(for: 2)
        #expect(await sent.frames == [.data(bytes[0..<6], end: false), .data(bytes[6..<10], end: false)])
        try await stream.receiveCredit(15)
        try await writing.value
        #expect(await sent.data == bytes)
    }

    @Test("credit goes back only for bytes that were read")
    func readerGivesCreditBack() async throws {
        let sent = Sent()
        let stream = FlowControlledStream(window: 10, maxDataBytes: 4) { await sent.append($0) }
        try await stream.receive(Data(repeating: 1, count: 4))
        try await stream.receive(Data(repeating: 2, count: 4))
        #expect(try await stream.read()?.count == 4)
        #expect(try await stream.read()?.count == 4)
        #expect(await sent.frames.isEmpty)
        // Both are dealt with once the reader comes back for more.
        async let next = stream.read()
        await sent.wait(for: 1)
        #expect(await sent.frames == [.window(8)])
        try await stream.receive(Data([3]))
        #expect(try await next == Data([3]))
    }

    @Test("a peer that sends more than its window is refused")
    func overrun() async throws {
        let stream = FlowControlledStream(window: 10) { _ in }
        try await stream.receive(Data(count: 8))
        await #expect(throws: FlowControlledStream.Failure.peerBrokeFlowControl) {
            try await stream.receive(Data(count: 3))
        }
        // Reading alone makes no room: the peer has not been told yet.
        _ = try await stream.read()
        await #expect(throws: FlowControlledStream.Failure.peerBrokeFlowControl) {
            try await stream.receive(Data(count: 3))
        }
        await #expect(throws: FlowControlledStream.Failure.peerBrokeFlowControl) {
            try await stream.receiveCredit(-1)
        }
    }

    @Test("each direction ends on its own")
    func halfClose() async throws {
        let sent = Sent()
        let stream = FlowControlledStream(window: 10, credit: 10) { await sent.append($0) }
        try await stream.endWriting()
        #expect(await sent.frames == [.data(Data(), end: true)])
        await #expect(throws: FlowControlledStream.Failure.closed) { try await stream.write(Data([1])) }
        try await stream.receive(Data([5]), end: true)
        #expect(try await stream.read() == Data([5]))
        #expect(try await stream.read() == nil)
        await #expect(throws: FlowControlledStream.Failure.peerBrokeFlowControl) {
            try await stream.receive(Data([6]))
        }
    }

    @Test("a closed stream still delivers what arrived, then says how it ended")
    func closeDrains() async throws {
        let clean = FlowControlledStream(window: 10) { _ in }
        try await clean.receive(Data([1]))
        await clean.close()
        #expect(try await clean.read() == Data([1]))
        #expect(try await clean.read() == nil)

        let broken = FlowControlledStream(window: 10) { _ in }
        try await broken.receive(Data([1]))
        await broken.close(error: SandboxStreamError(.failed))
        await broken.close()
        #expect(try await broken.read() == Data([1]))
        await #expect(throws: SandboxStreamError(.failed)) { try await broken.read() }
        await #expect(throws: SandboxStreamError(.failed)) { try await broken.write(Data([1])) }
    }

    @Test("closing and cancelling both release a waiting reader and writer")
    func releasesWaiters() async throws {
        let closed = FlowControlledStream(window: 10) { _ in }
        let reading = Task { try await closed.read() }
        let writing = Task { try await closed.write(Data([1])) }
        await closed.close(error: SandboxStreamError(.unavailable))
        await #expect(throws: SandboxStreamError(.unavailable)) { try await reading.value }
        await #expect(throws: SandboxStreamError(.unavailable)) { try await writing.value }

        let cancelled = FlowControlledStream(window: 10) { _ in }
        let tasks = [Task { _ = try await cancelled.read() }, Task { try await cancelled.write(Data([1])) }]
        for task in tasks { task.cancel() }
        for task in tasks { await #expect(throws: CancellationError.self) { try await task.value } }
    }

    @Test("two ends joined back to back move more than a window, slowly read")
    func endToEnd() async throws {
        let (toB, feedB) = AsyncStream.makeStream(of: FlowControlledStream.Frame.self)
        let (toA, feedA) = AsyncStream.makeStream(of: FlowControlledStream.Frame.self)
        let a = FlowControlledStream(window: 1000, credit: 1000, maxDataBytes: 90) { feedB.yield($0) }
        let b = FlowControlledStream(window: 1000, credit: 1000, maxDataBytes: 90) { feedA.yield($0) }
        func deliver(_ frames: AsyncStream<FlowControlledStream.Frame>, to stream: FlowControlledStream) -> Task<
            Void, any Error
        > {
            Task {
                for await frame in frames {
                    switch frame {
                    case .data(let data, let end): try await stream.receive(data, end: end)
                    case .window(let bytes): try await stream.receiveCredit(bytes)
                    }
                }
            }
        }
        let deliveries = [deliver(toB, to: b), deliver(toA, to: a)]
        let bytes = Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0) })
        async let writing: Void = {
            try await a.write(bytes)
            try await a.endWriting()
        }()
        var received = Data()
        while let part = try await b.read() {
            await Task.yield()
            received.append(part)
        }
        try await writing
        #expect(received == bytes)
        feedA.finish()
        feedB.finish()
        for delivery in deliveries { try await delivery.value }
    }
}
