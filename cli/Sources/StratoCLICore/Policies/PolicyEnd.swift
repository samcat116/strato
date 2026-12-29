import Foundation

/// When a policy ends, as `--until` takes it.
public enum PolicyEnd {
    /// A length of time from now (`12h`, `30d`, `2w`), a day (`2027-01-31`, which
    /// the policy still covers) or an ISO 8601 timestamp.
    public static func parse(_ text: String, now: Date = Date(), timeZone: TimeZone = .current) throws -> Date {
        // Not the person's own calendar, which may count years differently.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let units: [Character: Calendar.Component] = ["h": .hour, "d": .day, "w": .weekOfYear]
        if let unit = text.last.flatMap({ units[$0] }) {
            guard let count = Int(text.dropLast()), count > 0,
                let end = calendar.date(byAdding: unit, value: count, to: now)
            else { throw invalid(text) }
            return end
        }
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 3, parts.map(\.count) == [4, 2, 2], let year = Int(parts[0]), let month = Int(parts[1]),
            let day = Int(parts[2])
        {
            let components = DateComponents(year: year, month: month, day: day)
            guard components.isValidDate(in: calendar), let start = calendar.date(from: components),
                let end = calendar.date(byAdding: .day, value: 1, to: start)
            else { throw invalid(text) }
            return end
        }
        guard let date = try? Date(text, strategy: .iso8601) else { throw invalid(text) }
        return date
    }

    private static func invalid(_ text: String) -> CLIError {
        .config(
            "'\(text)' is no end for a policy. Use a length such as 12h, 30d or 2w, a day such as 2027-01-31, "
                + "or a time such as 2027-01-31T18:00:00Z.")
    }
}
