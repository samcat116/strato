import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension SandboxCommand {
    struct Snapshot: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage a sandbox's snapshots.",
            subcommands: [List.self, Create.self, Delete.self, Restore.self, Export.self, Download.self],
            defaultSubcommand: List.self
        )

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "List a sandbox's snapshots.")

            @OptionGroup var global: GlobalOptions
            @OptionGroup var paging: ListOptions

            @Argument(help: "Sandbox id.")
            var sandboxID: String

            func run() async throws {
                try await runHandlingCLIErrors {
                    let environment = try CLIEnvironment.resolve(global)
                    let client = environment.makeClient()
                    let snapshots = try await paging.collect(id: { $0.id }) { limit, offset in
                        let page = try await client.listSandboxSnapshots(
                            path: .init(sandboxID: sandboxID), query: .init(limit: limit, offset: offset)
                        ).ok.body.json
                        return (page.items, page.total, page.offset)
                    }
                    try printResult(snapshots, format: global.output) {
                        var table = TextTable(headers: [
                            "id", "name", "status", "size", "export requested", "exported", "expires", "created",
                            "error",
                        ])
                        for snapshot in snapshots {
                            table.addRow([
                                snapshot.id ?? "", snapshot.name, snapshot.status.rawValue,
                                snapshot.size.map(formatByteCount) ?? "",
                                snapshot.exportDesired.map { $0 ? "yes" : "no" } ?? "unknown",
                                formatDate(snapshot.exportedAt), formatDate(snapshot.expiresAt),
                                formatDate(snapshot.createdAt), snapshot.errorMessage ?? "",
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
                        successMessage: "Snapshot '\(snapshot.name)' (\(snapshot.id ?? "no id")) created.",
                        resourceID: snapshot.id)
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

extension SandboxCommand.Snapshot {
    struct Restore: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Rewind a sandbox in place, replacing its current state. Use fork to create a new sandbox.")
        @OptionGroup var options: SnapshotOptions

        func run() async throws {
            try await options.mutate("restored") { client in
                try await client.restoreSandboxSnapshot(
                    path: .init(sandboxID: options.sandboxID, snapshotID: options.snapshotID)
                ).accepted.body.json.mutationId
            }
        }
    }

    struct Export: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Export a snapshot to durable project storage.")
        @OptionGroup var options: SnapshotOptions

        func run() async throws {
            try await options.mutate("exported") { client in
                try await client.exportSandboxSnapshot(
                    path: .init(sandboxID: options.sandboxID, snapshotID: options.snapshotID)
                ).accepted.body.json.mutationId
            }
        }
    }

    struct SnapshotOptions: ParsableArguments {
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Sandbox id.") var sandboxID: String
        @Argument(help: "Snapshot id.") var snapshotID: String
        @Flag(name: .long, help: "Return the operation id immediately.") var noWait = false

        func mutate(_ action: String, request: (any APIProtocol) async throws -> String) async throws {
            try await runHandlingCLIErrors {
                let client = try CLIEnvironment.resolve(global).makeClient()
                let id = try await request(client)
                try await handleMutation(
                    AcceptedMutation(id: id), client: client, noWait: noWait, format: global.output,
                    successMessage: "Snapshot \(snapshotID) \(action).")
            }
        }
    }

    struct Download: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Save an exported snapshot artifact. Treat it as sensitive guest data.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Sandbox id.") var sandboxID: String
        @Argument(help: "Snapshot id.") var snapshotID: String
        @Argument(help: "Artifact kind: memory, vmstate, rootfs or config.")
        var kind: String
        @Option(name: .long, help: "New local file to write.") var file: String

        func run() async throws {
            try await runArtifactTransfer {
                let env = try CLIEnvironment.resolve(global)
                try await downloadSnapshotArtifact(
                    serverURL: env.serverURL, credentials: env.makeAuthenticatedSession().credentials,
                    sandboxID: sandboxID, snapshotID: snapshotID, kind: try listFilterValue(kind),
                    to: URL(fileURLWithPath: file))
                try printAcknowledgment(
                    "Saved \(kind) to \(file).", ids: ["file": file, "kind": kind], format: global.output)
            }
        }
    }
}
