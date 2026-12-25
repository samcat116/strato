import Foundation
import StratoAPIClient

public typealias LogEntry = Components.Schemas.LogEntry

/// Turns repeated log queries into a stream without gaps or repeats.
///
/// This works in whole seconds, because older servers report no finer times.
/// A query therefore resumes from the start of a second it has already read
/// part of. Lines also
/// become visible slightly out of order. Every query therefore reaches back a
/// little, and this remembers what it already returned from that stretch.
/// Lines are counted rather than collected in a set, because a program may
/// well print the same one twice in a second.
public struct LogFollower: Sendable {
    /// The API's largest page.
    public static let pageLimit = 1000
    /// How far behind the newest line a query starts.
    static let overlap: TimeInterval = 5

    private struct Line: Hashable {
        let timestamp: Date
        let message: String
        let labels: [String: String]
    }

    private var returned: [Line: Int] = [:]
    private var newest: TimeInterval?
    /// No query starts before this.
    private let origin: TimeInterval

    /// Where the next query starts, as the API's `start`.
    public private(set) var start: TimeInterval
    /// The last page was full, so more lines are already waiting.
    public private(set) var hasMore = false

    /// - Parameter start: where to begin while there are no lines at all.
    public init(start: Date) {
        origin = start.timeIntervalSince1970.rounded(.down)
        self.start = origin
    }

    /// Continues after `recent`, the newest lines there are, oldest first. If
    /// they fill a page, nothing older than them is returned.
    public init(after recent: [LogEntry], orFrom start: Date) {
        var start = start
        if recent.count >= Self.pageLimit, let first = recent.first, let last = recent.last {
            start = max(start, min(first.timestamp + 1, last.timestamp))
        }
        self.init(start: start)
        _ = take(recent)
    }

    /// Takes the page queried from `start`, oldest line first, and returns the
    /// lines that no earlier page had.
    public mutating func take(_ page: [LogEntry]) -> [LogEntry] {
        var seen: [Line: Int] = [:]
        var new: [LogEntry] = []
        for entry in page {
            let line = Line(
                timestamp: entry.timestamp, message: entry.message, labels: entry.labels.additionalProperties)
            seen[line, default: 0] += 1
            if seen[line, default: 0] > returned[line, default: 0] {
                returned[line, default: 0] += 1
                new.append(entry)
            }
        }
        hasMore = page.count >= Self.pageLimit
        let last = page.map(\.timestamp.timeIntervalSince1970).max()?.rounded(.down)
        newest = [newest, last].compactMap { $0 }.max()
        guard let newest else { return new }
        if hasMore, let last {
            // On to the rest, without reaching back until it has been read. If
            // the whole page is within one second, the rest of that second is
            // skipped, because asking again would return the same page forever.
            start = last > start ? last : start + 1
        } else {
            start = max(origin, newest - Self.overlap)
        }
        returned = returned.filter { $0.key.timestamp.timeIntervalSince1970 >= newest - Self.overlap }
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
