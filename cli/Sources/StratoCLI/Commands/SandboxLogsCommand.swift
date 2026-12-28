import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension SandboxCommand {
    struct Logs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print sandbox workload or exec logs.",
            discussion: """
                Workload stderr is written to stderr. With '-o json' every line is one JSON object on stdout. \
                Reading logs counts as activity and can keep the sandbox alive. Exec logs require sandbox:exec \
                and exclude interactive terminal sessions.
                """)

        enum Source: String, ExpressibleByArgument { case workload, exec }

        @OptionGroup var options: LogOptions
        @Argument(help: "Sandbox id.") var id: String
        @Option(name: .long, help: "Log source.") var source: Source = .workload
        @Option(name: .long, help: "Filter --source exec by session UUID.", transform: listFilterID)
        var session: String?

        func validate() throws {
            if session != nil && source != .exec { throw ValidationError("--session requires --source exec.") }
        }

        func run() async throws {
            try await options.stream { client, direction, start in
                try await client.listSandboxLogs(
                    path: .init(sandboxID: id),
                    query: .init(
                        limit: LogFollower.pageLimit, direction: direction, start: start,
                        source: source == .exec ? .exec : nil, sessionId: session)
                ).ok.body.json
            }
        }
    }
}

extension VMCommand {
    struct Logs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print VM logs, including agent events.")
        @OptionGroup var options: LogOptions
        @Argument(help: "VM id.") var id: String

        func run() async throws {
            // The server uses the supplied spelling to match Loki's case-sensitive UUID labels.
            guard let vmID = UUID(uuidString: id) else { throw ValidationError("Expected a VM UUID.") }
            try await options.stream { client, direction, start in
                try await client.listVMLogs(
                    path: .init(vmID: vmID.uuidString),
                    query: .init(limit: LogFollower.pageLimit, direction: direction, start: start)
                ).ok.body.json
            }
        }
    }
}

struct LogOptions: ParsableArguments {
    @OptionGroup var global: GlobalOptions
    @Flag(name: .shortAndLong, help: "Keep printing new lines until interrupted.") var follow = false
    @Option(name: .long, help: "How many of the most recent lines to print, up to 1000.") var tail = 100
    @Option(name: .long, help: "Look back this far, such as 90s, 15m, 2h or 1d. Defaults to 30 days.") var since:
        String?
    @Flag(name: .long, help: "Print each line's time before it.") var timestamps = false

    func validate() throws {
        guard (0...LogFollower.pageLimit).contains(tail) else {
            throw ValidationError("--tail must be between 0 and \(LogFollower.pageLimit).")
        }
    }

    func stream(
        _ query: (any APIProtocol, Components.Parameters.LogDirectionQuery, TimeInterval) async throws -> [LogEntry]
    ) async throws {
        try await runHandlingCLIErrors {
            let since = try since.map { Date(timeIntervalSinceNow: -(try parseDuration($0))) }
            let client = try CLIEnvironment.resolve(global).makeClient()
            let oldest = since ?? Date(timeIntervalSinceNow: -30 * 86400)
            let newest = try await query(client, .backward, oldest.timeIntervalSince1970)
            let recent = Array(newest.reversed())
            for entry in recent.suffix(tail) where entry.isAtOrAfter(oldest.timeIntervalSince1970) {
                try write(entry)
            }
            guard follow else { return }

            var follower = LogFollower(after: recent, orFrom: since ?? Date(timeIntervalSinceNow: -60))
            while true {
                if !follower.hasMore { try await Task.sleep(for: .seconds(2)) }
                let page = try await query(client, .forward, follower.start)
                for entry in follower.take(page) { try write(entry) }
                if follower.skippedTimestamp {
                    FileHandle.standardError.write(
                        Data("Warning: A full page shares a timestamp. Some log lines may be missing.\n".utf8))
                }
            }
        }
    }

    private func write(_ entry: LogEntry) throws {
        let isError = entry.labels.additionalProperties["stream"] == "stderr"
        switch global.output {
        case .json:
            FileHandle.standardOutput.write(Data((try renderJSONLine(entry) + "\n").utf8))
        case .table:
            let time = timestamps ? entry.timestamp.formatted(.iso8601) + " " : ""
            let handle = isError ? FileHandle.standardError : FileHandle.standardOutput
            handle.write(Data((time + entry.message + "\n").utf8))
        }
    }
}
