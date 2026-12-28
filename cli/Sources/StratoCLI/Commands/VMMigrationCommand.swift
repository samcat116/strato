import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension VMCommand {
    struct Migrate: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Move a running virtual machine to another host.",
            discussion: """
                The guest keeps running and pauses only for the final hand-over. Every volume of the VM must be in a \
                Ceph pool, and both hosts must support live migration. A VM of CPU type 'host' only moves to a host \
                with the same CPU model; any other type moves to every host of the same vendor that offers it.
                """)

        @OptionGroup var global: GlobalOptions
        @Argument(help: "VM id.") var id: String
        @Option(name: .long, help: "Id of the agent to move to. The scheduler picks one if omitted.")
        var to: String?
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let client = try CLIEnvironment.resolve(global).makeClient()
                var migration = try await client.migrateVM(
                    path: .init(vmID: id), body: .json(.init(targetAgentId: to))
                ).accepted.body.json
                if !noWait {
                    let tracking = "Migration \(migration.id) accepted. Track it with 'strato vm migrations \(id)'.\n"
                    FileHandle.standardError.write(Data(tracking.utf8))
                    migration = try await MigrationWaiter().wait(for: migration, client: client)
                }
                switch global.output {
                case .json:
                    print(try renderJSON(migration))
                case .table where noWait:
                    print("Migration \(migration.id) accepted: moving VM \(id) to agent \(migration.targetAgentId).")
                    print("Track it with 'strato vm migrations \(id)'.")
                case .table:
                    let pause = migration.downtimeMs.map { ", paused for \($0) ms" } ?? ""
                    print("VM \(id) moved to agent \(migration.targetAgentId)\(pause).")
                }
            }
        }
    }

    struct Migrations: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List a virtual machine's moves between hosts, newest first.")

        @OptionGroup var global: GlobalOptions
        @OptionGroup var paging: ListOptions
        @Argument(help: "VM id.") var id: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let client = try CLIEnvironment.resolve(global).makeClient()
                let migrations = try await paging.collect(id: { $0.id }) { limit, offset in
                    let page = try await client.listVMMigrations(
                        path: .init(vmID: id), query: .init(limit: limit, offset: offset)
                    ).ok.body.json
                    return (page.items, page.total, page.offset)
                }
                try printResult(migrations, format: global.output) {
                    var table = TextTable(headers: ["id", "status", "from", "to", "sent", "pause", "started", "error"])
                    for migration in migrations {
                        table.addRow([
                            migration.id, migration.status.rawValue, migration.sourceAgentId, migration.targetAgentId,
                            migration.transferredBytes.map(formatByteCount) ?? "",
                            migration.downtimeMs.map { "\($0) ms" } ?? "",
                            formatDate(migration.createdAt), migration.error ?? "",
                        ])
                    }
                    return table
                }
            }
        }
    }

    struct CancelMigration: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Cancel a virtual machine's move.",
            discussion: """
                A cancel can come too late: a guest that already runs on the new host stays there.

                If the target host dies during the hand-over, the guest stays paused on the source until that host \
                answers. --target-is-gone ends that wait. Use it only when the target is powered off for good: if it \
                is still running the guest, two copies write to the same disks and corrupt them.
                """)

        @OptionGroup var global: GlobalOptions
        @Argument(help: "VM id.") var id: String
        @Argument(help: "Migration id, from 'strato vm migrations'.") var migrationID: String
        @Flag(name: .long, help: "Vouch that the target host is powered off for good. Risks the VM's disks if wrong.")
        var targetIsGone = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let migration = try await CLIEnvironment.resolve(global).makeClient().cancelVMMigration(
                    path: .init(vmID: id, migrationID: migrationID),
                    body: .json(.init(targetIsGone: targetIsGone))
                ).accepted.body.json
                switch global.output {
                case .json: print(try renderJSON(migration))
                case .table: print("Cancelling the move of VM \(id). It is now \(migration.status.rawValue).")
                }
            }
        }
    }
}
