import Foundation
import StratoShared

/// What is in an account, and what is done with it.
extension ObjectGatewayClient {
    struct Usage: Sendable {
        var account: ObservedObjectAccountUsage
        /// By name.
        var buckets: [String: ObservedObjectBucketUsage]
    }

    func usage(of account: DesiredObjectAccount) async throws -> Usage {
        struct Bucket: Decodable {
            /// By what kind of objects they are, such as unfinished uploads.
            struct Category: Decodable {
                /// Each object rounded up to 4 KiB, which is how the gateway counts
                /// for an account's limit.
                let size_actual: Int64
                let num_objects: Int64
            }
            let bucket: String
            let owner: String
            let usage: [String: Category]
        }
        let operation = "show an account's buckets"
        // Asked for any user of an account, the gateway shows the whole account. It
        // takes no notice of an account's number, and shows everybody's buckets.
        let response = try await admin("GET", "/bucket", ["uid": Self.managerID(of: account), "stats": "true"])
        guard response.status == 200 else { throw refusal(response, to: operation) }
        var found: [Bucket] = []
        // The user is made along with the first bucket. About one that it doesn't
        // know, the gateway says nothing at all.
        if !response.body.isEmpty {
            guard let buckets = try? JSONDecoder().decode([Bucket].self, from: response.body) else {
                throw ObjectGatewayError.unexpectedAnswer(operation)
            }
            found = buckets.filter { $0.owner == account.accountID }
        }
        let buckets = Dictionary(
            found.map {
                (
                    $0.bucket,
                    ObservedObjectBucketUsage(
                        bytes: $0.usage.values.reduce(0) { $0 + $1.size_actual },
                        objects: $0.usage.values.reduce(0) { $0 + $1.num_objects })
                )
            }
        ) { $1 }
        return Usage(
            account: ObservedObjectAccountUsage(
                measuredAt: now(), bytes: buckets.values.reduce(0) { $0 + $1.bytes },
                objects: buckets.values.reduce(0) { $0 + $1.objects }, traffic: try await traffic(of: account)),
            buckets: buckets)
    }

    /// Nil when the gateway keeps no usage log, or doesn't let the administrator
    /// see it.
    private func traffic(of account: DesiredObjectAccount) async throws -> ObservedObjectAccountTraffic? {
        struct Log: Decodable {
            struct Summary: Decodable { let categories: [Category] }
            struct Category: Decodable {
                let category: String
                let ops: Int64
                let bytes_sent: Int64
                let bytes_received: Int64
            }
            let summary: [Summary]
        }
        let start = now().addingTimeInterval(-24 * 3600)
            .formatted(
                .verbatim(
                    "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):00:00",
                    timeZone: .gmt, calendar: .init(identifier: .gregorian)))
        let operation = "show an account's usage"
        let response = try await admin(
            "GET", "/usage", ["uid": account.accountID, "start": start, "show-entries": "False"])
        guard response.status != 403 else { return nil }
        guard response.status == 200 else { throw refusal(response, to: operation) }
        guard let log = try? JSONDecoder().decode(Log.self, from: response.body) else {
            throw ObjectGatewayError.unexpectedAnswer(operation)
        }
        // Strato looks at every bucket more often than that, so a log is never
        // empty.
        guard !log.summary.isEmpty else { return nil }
        let categories = log.summary.flatMap(\.categories).filter { Self.isAboutObjects($0.category) }
        return ObservedObjectAccountTraffic(
            requests: categories.reduce(0) { $0 + $1.ops },
            receivedBytes: categories.reduce(0) { $0 + $1.bytes_received },
            sentBytes: categories.reduce(0) { $0 + $1.bytes_sent })
    }

    /// Leaves out what is about buckets' settings, users and roles, which are
    /// mostly Strato's own requests.
    static func isAboutObjects(_ category: String) -> Bool {
        category == "list_bucket" || category.contains("multipart")
            || (category.contains("obj") && !category.contains("bucket_obj"))
    }
}
