import Foundation
import StratoAPIClient

public typealias LogEntry = Components.Schemas.LogEntry

extension LogEntry {
    fileprivate var logTime: TimeInterval { unixTime ?? timestamp.timeIntervalSince1970 }

    /// Older servers expose only the whole second containing the entry.
    public func isAtOrAfter(_ start: TimeInterval) -> Bool {
        logTime >= (unixTime == nil ? start.rounded(.down) : start)
    }
}

/// Continues from the API's fractional Unix timestamp. Forward queries are
/// inclusive, and a short page allows us to go back a few seconds for late
/// arrivals. Count occurrences so repeated messages aren't lost.
public struct LogFollower: Sendable {
    /// The API's largest page.
    public static let pageLimit = 1000
    /// How far behind the newest line a query starts.
    static let overlap: TimeInterval = 5
    // LokiService subtracts 1 µs from a fractional query start. Keep those
    // lines too, plus room for rounding when converting Unix times to Double.
    private static let tolerance: TimeInterval = 0.000002

    private struct Line: Hashable {
        let timestamp: TimeInterval
        let message: String
        let labels: [String: String]
    }

    private var returned: [Line: Int] = [:]
    private var newest: TimeInterval?
    /// No query starts before this.
    private var origin: TimeInterval

    /// Where the next query starts, as the API's `start`.
    public private(set) var start: TimeInterval
    /// The last page was full, so more lines are already waiting.
    public private(set) var hasMore = false

    /// A full page could not be paged further with the server's time precision.
    public private(set) var skippedTimestamp = false

    /// - Parameter start: where to begin while there are no lines at all.
    public init(start: Date) {
        origin = start.timeIntervalSince1970
        self.start = origin
    }

    /// Continues after `recent`, the newest lines there are, oldest first. If
    /// they fill a page, nothing older than them is returned.
    public init(after recent: [LogEntry], orFrom start: Date) {
        self.init(start: start)
        _ = take(recent)
        if hasMore, let first = recent.first, let last = recent.last {
            // A full backward query may cut through several lines sharing the
            // oldest timestamp. Exclude that instant from overlap reads so the
            // omitted history cannot appear as new output, even with --tail 0.
            let boundary = first.unixTime?.nextUp ?? min(first.logTime + 1, last.logTime)
            origin = max(start.timeIntervalSince1970, boundary)
            self.start = max(origin, last.logTime)
            skippedTimestamp = false
        }
    }

    /// Takes the page queried from `start`, oldest line first, and returns the
    /// lines that no earlier page had.
    public mutating func take(_ page: [LogEntry]) -> [LogEntry] {
        var seen: [Line: Int] = [:]
        var new: [LogEntry] = []
        for entry in page where entry.isAtOrAfter(origin) {
            let line = Line(
                timestamp: entry.logTime, message: entry.message, labels: entry.labels.additionalProperties)
            seen[line, default: 0] += 1
            if seen[line, default: 0] > returned[line, default: 0] {
                returned[line, default: 0] += 1
                new.append(entry)
            }
        }
        hasMore = page.count >= Self.pageLimit
        skippedTimestamp = false
        let last = page.last?.logTime
        newest = [newest, last].compactMap { $0 }.max()
        guard let newest else { return new }
        if hasMore, let last {
            if last > start {
                start = last
            } else {
                // A full page with no progress would repeat forever. Escape
                // Loki's 1 µs inclusive tolerance (or a whole legacy second)
                // and remember that floor for later overlap reads.
                skippedTimestamp = true
                start = page.last?.unixTime == nil ? start.rounded(.down) + 1 : start + Self.tolerance
                origin = start
            }
        } else {
            start = max(origin, newest - Self.overlap)
        }
        returned = returned.filter { $0.key.timestamp >= newest - Self.overlap - Self.tolerance }
        return new
    }
}

/// Reads a duration such as `90s`, `15m`, `2h` or `1d`.
public func parseDuration(_ text: String) throws -> TimeInterval {
    let units: [Character: Double] = ["s": 1, "m": 60, "h": 3600, "d": 86400]
    guard let unit = text.last.flatMap({ units[$0] }), let count = UInt32(text.dropLast()), count > 0 else {
        throw CLIError.config("'\(text)' is not a duration. Use a number and a unit, such as 90s, 15m, 2h or 1d.")
    }
    return Double(count) * unit
}
