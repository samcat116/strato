import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension SandboxCommand {
    struct Snapshot: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage a sandbox's snapshots.",
            subcommands: [List.self, Create.self, Delete.self],
            defaultSubcommand: List.self
        )

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "List a sandbox's snapshots.")

            @OptionGroup var global: GlobalOptions

            @Argument(help: "Sandbox id.")
            var sandboxID: String

            func run() async throws {
                try await runHandlingCLIErrors {
                    let environment = try CLIEnvironment.resolve(global)
                    let snapshots = try await environment.makeClient()
                        .listSandboxSnapshots(
                            path: .init(sandboxID: sandboxID), query: .init(limit: listPageLimit)
                        ).ok.body.json.items
                    try printResult(snapshots, format: global.output) {
                        var table = TextTable(headers: ["id", "name", "status", "size", "expires", "created"])
                        for snapshot in snapshots {
                            table.addRow([
                                snapshot.id ?? "", snapshot.name, snapshot.status.rawValue,
                                snapshot.size.map(formatByteCount) ?? "", formatDate(snapshot.expiresAt),
                                formatDate(snapshot.createdAt),
                            ])
                        }
                        return table
                    }
                }
            }
        }

        struct Create: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Snapshot a sandbox's memory and disk.",
                discussion: "The sandbox keeps running unless --stop or --suspend is given.")

            @OptionGroup var global: GlobalOptions

            @Argument(help: "Sandbox id.")
            var sandboxID: String

            @Option(name: .long, help: "Snapshot name; the server picks one if omitted.")
            var name: String?

            @Flag(name: .long, help: "Leave the sandbox stopped afterwards.")
            var stop = false

            @Flag(name: .long, help: "Suspend the sandbox afterwards, which also frees its host memory.")
            var suspend = false

            @Option(
                name: .long,
                help: "How long to keep the snapshot, in seconds. 0 keeps it until deleted; omit for the default.")
            var ttl: Int?

            @Flag(name: .long, help: "Return immediately instead of waiting for the operation.")
            var noWait = false

            func run() async throws {
                try await runHandlingCLIErrors {
                    let client = try CLIEnvironment.resolve(global).makeClient()
                    let (accepted, snapshot) = try await requestSandboxSnapshot(
                        client, sandboxID: sandboxID, name: name, stop: stop, suspend: suspend, ttlSeconds: ttl)
                    try await handleMutation(
                        accepted, client: client, noWait: noWait, format: global.output,
                        successMessage: "Snapshot '\(snapshot.name)' (\(snapshot.id ?? "no id")) created.")
                }
            }
        }

        struct Delete: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Delete a sandbox snapshot.")

            @OptionGroup var global: GlobalOptions

            @Argument(help: "Sandbox id.")
            var sandboxID: String

            @Argument(help: "Snapshot id.")
            var snapshotID: String

            @Flag(name: .long, help: "Return immediately instead of waiting for the operation.")
            var noWait = false

            func run() async throws {
                try await runHandlingCLIErrors {
                    let client = try CLIEnvironment.resolve(global).makeClient()
                    let accepted = try await client.deleteSandboxSnapshot(
                        path: .init(sandboxID: sandboxID, snapshotID: snapshotID)
                    ).accepted.body.json
                    try await handleMutation(
                        AcceptedMutation(id: accepted.mutationId), client: client, noWait: noWait,
                        format: global.output, successMessage: "Snapshot \(snapshotID) deleted.")
                }
            }
        }
    }
}
