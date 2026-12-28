import Foundation
import Testing

@testable import StratoCLICore

@Suite("Log follower")
struct LogFollowerTests {
    static func entry(_ second: Double, _ message: String, stream: String = "stdout") -> LogEntry {
        LogEntry(
            timestamp: Date(timeIntervalSince1970: second), message: message,
            labels: .init(additionalProperties: ["stream": stream]))
    }

    /// What the server has, answered as the API does: from a whole second on,
    /// oldest first, one page at most.
    static func query(_ lines: [LogEntry], from start: TimeInterval) -> [LogEntry] {
        Array(
            lines.filter { $0.timestamp.timeIntervalSince1970 >= start }
                .sorted { $0.timestamp < $1.timestamp }
                .prefix(LogFollower.pageLimit))
    }

    @Test("Overlapping pages return each line once, late and repeated lines included")
    func overlapIsRemoved() {
        var follower = LogFollower(start: Date(timeIntervalSince1970: 0))
        var server = [Self.entry(100, "a"), Self.entry(100, "same"), Self.entry(103, "b")]
        #expect(follower.take(Self.query(server, from: follower.start)).map(\.message) == ["a", "same", "b"])
        #expect(follower.take(Self.query(server, from: follower.start)).isEmpty)

        server += [
            Self.entry(100, "same"), Self.entry(101, "late"), Self.entry(103, "b", stream: "stderr"),
            Self.entry(104, "c"),
        ]
        #expect(
            follower.take(Self.query(server, from: follower.start)).map(\.message) == ["same", "late", "b", "c"])
        #expect(follower.take(Self.query(server, from: follower.start)).isEmpty)
        #expect(!follower.hasMore)
    }

    @Test("A fractional --since survives an empty tail and filters entries within the server's tolerance")
    func emptyPages() {
        let since = Date(timeIntervalSince1970: 50.7)
        var follower = LogFollower(after: [], orFrom: since)
        #expect(follower.take([]).isEmpty)
        #expect(follower.start == since.timeIntervalSince1970)
        var old = Self.entry(50, "before")
        old.unixTime = follower.start - 0.0000005
        var current = Self.entry(50, "at")
        current.unixTime = follower.start
        #expect(follower.take([old, current]) == [current])
        #expect(follower.start == since.timeIntervalSince1970)
    }

    @Test("The server's fractional overlap never replays a line just outside the cache boundary")
    func fractionalOverlap() {
        var early = Self.entry(100, "early")
        early.unixTime = 100.4999995
        var last = Self.entry(105, "last")
        last.unixTime = 105.5
        let page = [early, last]
        var follower = LogFollower(after: page, orFrom: Date(timeIntervalSince1970: 90))
        for _ in 0..<3 {
            #expect(follower.start == 100.5)
            let response = page.filter { ($0.unixTime ?? 0) >= follower.start - 0.000001 }
            #expect(follower.take(response).isEmpty)
        }
    }

    @Test("A full backward page excludes older messages sharing its first fractional timestamp")
    func tiedTailBoundary() {
        let first = 100.25
        let times = [first] + (0..<1000).map { first + Double($0) / 1000 }
        let server = times.enumerated().map { index, time -> LogEntry in
            var entry = Self.entry(time.rounded(.down), "line \(index)")
            entry.unixTime = time
            return entry
        }
        var follower = LogFollower(
            after: Array(server.suffix(LogFollower.pageLimit)), orFrom: Date(timeIntervalSince1970: 90))
        for _ in 0..<2 {
            let response = server.filter { ($0.unixTime ?? 0) >= follower.start - 0.000001 }
            #expect(follower.take(Array(response.prefix(LogFollower.pageLimit))).isEmpty)
        }
        var late = Self.entry(100, "late")
        late.unixTime = first.nextUp
        #expect(follower.take([late]) == [late])
    }

    @Test("A burst longer than a page is read to its end")
    func burst() {
        var follower = LogFollower(start: Date(timeIntervalSince1970: 0))
        let server = (0..<3500).map { Self.entry(Double(100 + $0 / 400), "line \($0)") }
        var messages: [String] = []
        for _ in 0..<20 {
            messages += follower.take(Self.query(server, from: follower.start)).map(\.message)
            if !follower.hasMore { break }
        }
        #expect(messages == server.map(\.message))
    }

    @Test("A line that shows up late right after a full page is still returned")
    func lateLineAfterFullPage() {
        var server = (0..<1000).map { Self.entry(Double(90 + $0 / 100), "line \($0)") }
        var follower = LogFollower(after: server, orFrom: Date(timeIntervalSince1970: 0))
        #expect(follower.hasMore)
        #expect(follower.take(Self.query(server, from: follower.start)).isEmpty)
        server.append(Self.entry(98, "late"))
        #expect(follower.take(Self.query(server, from: follower.start)).map(\.message) == ["late"])
    }

    @Test("Following starts after the newest page, without what was too old for it")
    func startsAfterRecent() {
        let server = (0..<1500).map { Self.entry(Double(98 + $0 / 500), "line \($0)") }
        var follower = LogFollower(after: Array(server.suffix(1000)), orFrom: Date(timeIntervalSince1970: 0))
        for _ in 0..<6 { #expect(follower.take(Self.query(server, from: follower.start)).isEmpty) }
    }

    @Test("A busy second can span multiple pages with repeated messages at fractional times")
    func fractionalBurst() {
        var follower = LogFollower(start: Date(timeIntervalSince1970: 100))
        let server = (1...2500).map { index -> LogEntry in
            var line = Self.entry(100, "same")
            line.unixTime = 100 + Double(index) / 3000
            return line
        }
        var received: [LogEntry] = []
        for _ in 0..<6 {
            let page = server.filter { ($0.unixTime ?? 0) >= follower.start - 0.000001 }
            received += follower.take(Array(page.prefix(LogFollower.pageLimit)))
            #expect(!follower.skippedTimestamp)
            if !follower.hasMore { break }
        }
        #expect(received == server)

        // A backward tail seeds the deduplicator without reprinting older lines.
        follower = LogFollower(after: Array(server.suffix(1000)), orFrom: Date(timeIntervalSince1970: 100))
        for _ in 0..<5 {
            let page = server.filter { ($0.unixTime ?? 0) >= follower.start - 0.000001 }
            #expect(follower.take(Array(page.prefix(LogFollower.pageLimit))).isEmpty)
        }
    }

    @Test("An unpageable fractional timestamp warns and still reaches later lines in that second")
    func sameInstant() {
        var follower = LogFollower(start: Date(timeIntervalSince1970: 100))
        var line = Self.entry(100, "same")
        line.unixTime = 100.01
        let page = Array(repeating: line, count: LogFollower.pageLimit)
        #expect(follower.take(page).count == page.count)
        #expect(!follower.skippedTimestamp)
        #expect(follower.take(page).isEmpty)
        #expect(follower.skippedTimestamp)
        #expect(follower.start > 100.010001 && follower.start < 100.1)
        line.unixTime = 100.1
        #expect(follower.take([line]) == [line])
        #expect(!follower.skippedTimestamp)
    }

    @Test("A second with more lines than a page does not stall the stream")
    func crowdedSecond() {
        var follower = LogFollower(start: Date(timeIntervalSince1970: 100))
        let server = (0..<1200).map { Self.entry(100, "line \($0)") } + [Self.entry(101, "after")]
        var messages: [String] = []
        for _ in 0..<5 { messages += follower.take(Self.query(server, from: follower.start)).map(\.message) }
        #expect(messages.count == 1001)
        #expect(messages.last == "after")
    }

    @Test(
        "Durations take one number and one unit",
        arguments: [("90s", 90.0), ("15m", 900), ("2h", 7200), ("1d", 86400)])
    func durations(text: String, seconds: Double) throws {
        #expect(try parseDuration(text) == seconds)
    }

    @Test("Other durations are refused", arguments: ["", "s", "10", "0m", "-5m", "1.5h", "5 m", "1w"])
    func badDurations(text: String) {
        #expect(throws: CLIError.self) { try parseDuration(text) }
    }
}
