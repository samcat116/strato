import Foundation

/// An ISO 8601 timestamp such as `2026-07-09T12:00:00.123Z`, checked in full.
///
/// Foundation's own parsers can accept only the start of a text, or turn an invalid
/// day such as February 30 into another one.
public enum InternetDate {
    /// Nil when it isn't one.
    public static func parse(_ text: String) -> Date? {
        guard
            let parts = text.wholeMatch(
                of: /([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})/)
        else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        formatter.isLenient = false
        return formatter.date(from: String(parts.1) + String(parts.3))?
            .addingTimeInterval(parts.2.flatMap { Double($0) } ?? 0)
    }
}
