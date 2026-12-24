import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension SandboxCommand {
    struct Logs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print a sandbox's workload output.",
            discussion: """
                Lines the workload wrote to stderr go to stderr, the rest to stdout. With '-o json' every \
                line is one JSON object on stdout, and its 'stream' label tells the two apart. \
                Without --since, it looks for lines of the last 30 days. Reading logs counts as activity, so \
                following them keeps a sandbox alive unless its TTL is only a few seconds.
                """)

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Sandbox id.")
        var id: String

        @Flag(name: .shortAndLong, help: "Keep printing new lines until interrupted.")
        var follow = false

        @Option(name: .long, help: "How many of the most recent lines to print, up to 1000.")
        var tail = 100

        @Option(name: .long, help: "Only print lines newer than this, such as 90s, 15m, 2h or 1d.")
        var since: String?

        @Flag(name: .long, help: "Print each line's time before it.")
        var timestamps = false

        func validate() throws {
            guard (0...LogFollower.pageLimit).contains(tail) else {
                throw ValidationError("--tail must be between 0 and \(LogFollower.pageLimit).")
            }
        }

        func run() async throws {
            try await runHandlingCLIErrors {
                let since = try since.map { Date(timeIntervalSinceNow: -(try parseDuration($0))) }
                let client = try CLIEnvironment.resolve(global).makeClient()
                // The server looks at one day unless told otherwise, and Loki
                // refuses ranges beyond 30 days by default.
                let oldest = since ?? Date(timeIntervalSinceNow: -30 * 86400)
                let newestFirst = try await client.listSandboxLogs(
                    path: .init(sandboxID: id),
                    query: .init(
                        limit: LogFollower.pageLimit, direction: .backward,
                        start: oldest.timeIntervalSince1970)
                ).ok.body.json
                let recent = Array(newestFirst.reversed())
                for entry in recent.suffix(tail) { try write(entry) }
                guard follow else { return }

                var follower = LogFollower(after: recent, orFrom: since ?? Date(timeIntervalSinceNow: -60))
                while true {
                    if !follower.hasMore { try await Task.sleep(for: .seconds(2)) }
                    let page = try await client.listSandboxLogs(
                        path: .init(sandboxID: id),
                        query: .init(limit: LogFollower.pageLimit, direction: .forward, start: follower.start)
                    ).ok.body.json
                    for entry in follower.take(page) { try write(entry) }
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
}
