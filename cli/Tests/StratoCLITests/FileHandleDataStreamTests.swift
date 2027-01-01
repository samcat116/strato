import Foundation
import Testing

@testable import StratoCLICore

/// `sandbox exec`, `vm exec` and `sandbox attach` close the remote command's
/// input when this stream ends, so a missed end of file hangs the command.
@Suite("File handle data stream", .timeLimit(.minutes(1)))
struct FileHandleDataStreamTests {
    private func collect(_ handle: FileHandle) async -> Data {
        var received = Data()
        for await data in fileHandleDataStream(handle) { received.append(data) }
        return received
    }

    @Test("A pipe closed before reading starts delivers its data and ends")
    func writerClosedEarly() async throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data("hello\n".utf8))
        try pipe.fileHandleForWriting.close()

        #expect(await collect(pipe.fileHandleForReading) == Data("hello\n".utf8))
    }

    @Test("A pipe closed while the reader waits ends the stream")
    func writerClosedLate() async throws {
        let pipe = Pipe()
        async let received = collect(pipe.fileHandleForReading)
        try pipe.fileHandleForWriting.write(contentsOf: Data("first".utf8))
        try await Task.sleep(for: .milliseconds(500))
        try pipe.fileHandleForWriting.write(contentsOf: Data(" second".utf8))
        try pipe.fileHandleForWriting.close()

        #expect(await received == Data("first second".utf8))
    }

    @Test("/dev/null ends at once")
    func devNull() async throws {
        let handle = try #require(FileHandle(forReadingAtPath: "/dev/null"))
        #expect(await collect(handle).isEmpty)
    }

    @Test("A regular file larger than one read arrives whole and in order")
    func regularFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let contents = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        try contents.write(to: url)

        let handle = try FileHandle(forReadingFrom: url)
        #expect(await collect(handle) == contents)
    }

    @Test("An empty regular file ends at once")
    func emptyRegularFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data().write(to: url)

        #expect(await collect(try FileHandle(forReadingFrom: url)).isEmpty)
    }

    @Test("Cancelling the consumer leaves later input unread")
    func cancellation() async throws {
        let pipe = Pipe()
        let consumer = Task { await collect(pipe.fileHandleForReading) }
        try await Task.sleep(for: .milliseconds(100))
        consumer.cancel()
        #expect(await consumer.value.isEmpty)

        // Longer than the reader takes to notice that it should stop.
        try await Task.sleep(for: .milliseconds(500))
        try pipe.fileHandleForWriting.write(contentsOf: Data("later".utf8))
        try pipe.fileHandleForWriting.close()
        #expect(try pipe.fileHandleForReading.readToEnd() == Data("later".utf8))
    }
}
