import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

/// Validate the full value before forwarding the original spelling and precision.
/// Foundation's ISO 8601 parsers can otherwise accept a prefix or normalize an invalid day.
func checkedInternetDate(_ value: String) throws -> Date {
    let invalid = ValidationError("Expected an ISO 8601 timestamp such as 2026-07-09T12:00:00.123Z.")
    guard
        let parts = value.wholeMatch(
            of: /([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})/
        )
    else { throw invalid }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
    formatter.isLenient = false
    guard let base = formatter.date(from: String(parts.1) + String(parts.3)) else { throw invalid }
    let fraction = parts.2.flatMap { Double($0) } ?? 0
    return base.addingTimeInterval(fraction)
}

private struct AuditPeriod: ParsableArguments {
    @Option(name: .long, help: "Earliest event time (ISO 8601 or Unix seconds).") var from: String?
    @Option(name: .long, help: "Latest event time (ISO 8601 or Unix seconds), capped at the CLI start time.")
    var to: String?

    private func date(_ value: String) throws -> Date {
        if value.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?/) != nil, let seconds = Double(value), seconds.isFinite,
            (-62135596800...253402300799).contains(seconds)
        {
            return Date(timeIntervalSince1970: seconds)
        }
        return try checkedInternetDate(value)
    }

    /// The server lists newest first and can audit the GET itself. Freeze the time
    /// window before fetching any page so new events don't shift later offsets.
    func bounds() throws -> (from: String?, to: String) {
        let now = Date()
        let start = try from.map(date)
        let end = try to.map(date)
        if let start, let end, start > end {
            throw ValidationError("--from must not be later than --to.")
        }
        if let end, let to, end <= now { return (from, to) }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return (from, formatter.string(from: now))
    }
}

struct AuditCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "audit", abstract: "Inspect audit events.",
        subcommands: [List.self, Org.self])

    struct List: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "list", abstract: "List audit events across all organizations.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Event type.") var eventType: String?
        @Option(name: .long, help: "User UUID.", transform: listFilterID) var user: String?
        @Option(name: .long, help: "Org UUID.", transform: listFilterID) var org: String?
        @Option(name: .long, help: "Resource type.") var resourceType: String?
        @Option(name: .long, help: "Resource.") var resource: String?
        @Flag(name: .long, inversion: .prefixedNo, help: "Admin only.") var adminOnly: Bool?
        @OptionGroup private var period: AuditPeriod
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let (from, to) = try period.bounds()
            return try await paging.collect(id: { $0.id }) { limit, offset in
                let page = try await client.listAuditEvents(
                    query: .init(
                        eventType: eventType, userID: user, organizationID: org, resourceType: resourceType,
                        resourceID: resource, adminOnly: adminOnly, from: from, to: to, limit: limit, offset: offset)
                ).ok.body.json
                return (page.events, page.total, page.offset)
            }
        }
    }

    struct Org: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "org", abstract: "List audit events for one organization.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Event type.") var eventType: String?
        @Option(name: .long, help: "User UUID.", transform: listFilterID) var user: String?
        @Option(name: .long, help: "Resource type.") var resourceType: String?
        @Option(name: .long, help: "Resource.") var resource: String?
        @Flag(name: .long, inversion: .prefixedNo, help: "Admin only.") var adminOnly: Bool?
        @OptionGroup private var period: AuditPeriod
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let (from, to) = try period.bounds()
            return try await paging.collect(id: { $0.id }) { limit, offset in
                let page = try await client.listOrganizationAuditEvents(
                    path: .init(organizationID: org),
                    query: .init(
                        eventType: eventType, userID: user, resourceType: resourceType, resourceID: resource,
                        adminOnly: adminOnly, from: from, to: to, limit: limit, offset: offset)
                ).ok.body.json
                return (page.events, page.total, page.offset)
            }
        }
    }
}
