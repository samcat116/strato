import Foundation
import Logging
import Testing

@testable import App

@Suite("Exec input queue")
struct ExecInputQueueTests {
    private let admission = InteractiveSessionAdmission(
        limits: InteractiveOutputLimits(
            sessionBytes: 200_000, sessionFrames: 8, replicaBytes: 250_000, replicaSessions: 8),
        logger: Logger(label: "test"))

    private func drain(_ queue: ExecInputQueue) -> [ExecInputQueue.Item] {
        var items: [ExecInputQueue.Item] = []
        while let item = queue.next() { items.append(item) }
        return items
    }

    @Test("Waiting frames are joined in order, and the reader is told once")
    func joinsFrames() {
        let queue = ExecInputQueue(admission: admission)
        #expect(queue.append(Data("one ".utf8)) == .wake)
        #expect(queue.append(Data("two".utf8)) == .queued)
        #expect(queue.appendEOF() == .queued)
        #expect(drain(queue) == [.data(Data("one two".utf8)), .eof])
        #expect(queue.append(Data("three".utf8)) == .wake)
    }

    @Test("Input and resizes keep their order, and only resizes in a row replace each other")
    func keepsOrder() {
        let queue = ExecInputQueue(admission: admission)
        #expect(queue.append(Data("before".utf8)) == .wake)
        #expect(queue.resize(rows: 1, cols: 1) == .queued)
        #expect(queue.resize(rows: 24, cols: 80) == .queued)
        #expect(queue.append(Data("after".utf8)) == .queued)
        #expect(queue.resize(rows: 50, cols: 132) == .queued)
        #expect(
            drain(queue) == [
                .data(Data("before".utf8)), .resize(rows: 24, cols: 80), .data(Data("after".utf8)),
                .resize(rows: 50, cols: 132),
            ])
        #expect(admission.snapshot.queuedBytes == 0)
    }

    @Test("Resizes between input count toward the limit")
    func boundsResizes() {
        let queue = ExecInputQueue(admission: admission)
        var admissions: [ExecInputQueue.Admission] = []
        for _ in 0..<5_000 where admissions.last != .overflow {
            admissions.append(queue.append(Data("x".utf8)))
            admissions.append(queue.resize(rows: 24, cols: 80))
        }
        #expect(admissions.last == .overflow)
        #expect(admission.snapshot.queuedBytes <= 200_000)
        queue.close()
        #expect(admission.snapshot.queuedBytes == 0)
    }

    @Test("No message is larger than a guest accepts")
    func splitsMessages() {
        let queue = ExecInputQueue(admission: admission)
        let input = Data((0..<150_000).map { UInt8($0 % 251) })
        #expect(queue.append(input.prefix(70_000)) == .wake)
        #expect(queue.append(input.dropFirst(70_000)) == .queued)
        let chunks = drain(queue).compactMap { item -> Data? in
            guard case .data(let data) = item else { return nil }
            return data
        }
        #expect(chunks.allSatisfy { $0.count <= ExecInputQueue.messageBytes })
        #expect(chunks.reduce(Data(), +) == input)
        #expect(admission.snapshot.queuedBytes == 0)
    }

    @Test("A session and the replica each have a limit")
    func overflows() {
        let queue = ExecInputQueue(admission: admission)
        let other = ExecInputQueue(admission: admission)
        #expect(queue.append(Data(count: 200_000)) == .wake)
        #expect(queue.append(Data(count: 1)) == .overflow)
        #expect(other.append(Data(count: 60_000)) == .overflow)
        #expect(other.append(Data(count: 50_000)) == .wake)
    }

    @Test("A closed queue drops its input and end-of-input, and gives its bytes back")
    func closeDropsEverything() {
        let queue = ExecInputQueue(admission: admission)
        #expect(queue.append(Data("lost".utf8)) == .wake)
        #expect(queue.appendEOF() == .queued)
        queue.close()
        #expect(queue.append(Data("later".utf8)) == .queued)
        #expect(drain(queue).isEmpty)
        #expect(admission.snapshot.queuedBytes == 0)
    }
}
