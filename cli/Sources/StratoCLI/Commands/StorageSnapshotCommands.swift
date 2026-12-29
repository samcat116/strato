import ArgumentParser
import StratoAPIClient
import StratoCLICore

extension VMCommand {
    struct Snapshot: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage VM checkpoints including guest memory, device state and disks.",
            subcommands: [
                List.self, Create.self, Restore.self, Delete.self, LabelsCommand<VMSnapshotMetadataTarget>.self,
            ], defaultSubcommand: List.self)

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "List VM checkpoints.")
            @OptionGroup var global: GlobalOptions
            @OptionGroup var filters: MetadataFilterOptions
            @OptionGroup var paging: ListOptions
            @Argument(help: "VM id.") var vm: String

            func run() async throws {
                try await runHandlingCLIErrors {
                    let client = try CLIEnvironment.resolve(global).makeClient()
                    let snapshots = try await paging.collect(id: { $0.id }) { limit, offset in
                        let page = try await client.listVMSnapshots(
                            path: .init(vmID: vm), query: .init(filter: filters.query, limit: limit, offset: offset)
                        ).ok.body.json
                        return (page.items, page.total, page.offset)
                    }
                    try printResult(snapshots, format: global.output) {
                        var table = TextTable(headers: ["id", "name", "status", "size", "expires", "created", "error"])
                        for snapshot in snapshots {
                            table.addRow([
                                snapshot.id ?? "", snapshot.name, snapshot.status.rawValue,
                                snapshot.size.map(formatByteCount) ?? "", formatDate(snapshot.expiresAt),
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
                abstract: "Checkpoint a running or paused VM. Writable disks must use qcow2.")
            @OptionGroup private var options: MutationOptions
            @OptionGroup var metadataOptions: NewMetadataOptions
            @Argument(help: "VM id.") var vm: String
            @Option(name: .long, help: "Checkpoint name.") var name: String?
            @Option(name: .long, help: "Checkpoint description.") var description: String?
            @Option(name: .long, help: "Retention time in seconds.") var ttl: Int?

            func run() async throws {
                try await options.perform { client in
                    let result = try await client.createVMSnapshot(
                        path: .init(vmID: vm),
                        body: .json(
                            .init(
                                name: name, description: description, labels: try metadataOptions.labels,
                                annotations: try metadataOptions.annotations, ttlSeconds: ttl))
                    ).accepted.body.json
                    return (result.mutationId, result.resource.id, "Checkpoint \(result.resource.id ?? "") created.")
                }
            }
        }

        struct Restore: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Rewind a VM to a checkpoint and resume it. Later writes will be lost.")
            @OptionGroup private var options: MutationOptions
            @Argument(help: "VM id.") var vm: String
            @Argument(help: "Checkpoint id.") var snapshot: String

            func run() async throws {
                try await options.perform { client in
                    let result = try await client.restoreVMSnapshot(
                        path: .init(vmID: vm, snapshotID: snapshot)
                    ).accepted.body.json
                    return (result.mutationId, vm, "VM \(vm) restored from \(snapshot).")
                }
            }
        }

        struct Delete: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Delete a VM checkpoint.")
            @OptionGroup private var options: MutationOptions
            @Argument(help: "VM id.") var vm: String
            @Argument(help: "Checkpoint id.") var snapshot: String

            func run() async throws {
                try await options.perform { client in
                    let result = try await client.deleteVMSnapshot(
                        path: .init(vmID: vm, snapshotID: snapshot)
                    ).accepted.body.json
                    return (result.mutationId, snapshot, "Checkpoint \(snapshot) deleted.")
                }
            }
        }
    }
}

extension VolumeCommand {
    struct Snapshot: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage volume snapshots.",
            subcommands: [
                List.self, Create.self, Restore.self, Export.self, Delete.self,
                LabelsCommand<VolumeSnapshotMetadataTarget>.self,
            ], defaultSubcommand: List.self)

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "List snapshots of a volume or project.")
            @OptionGroup var global: GlobalOptions
            @OptionGroup var filters: MetadataFilterOptions
            @OptionGroup var paging: ListOptions
            @Argument(help: "Volume id. Omit to list the project's snapshots.") var volume: String?
            @Option(name: .long, help: "Project id (defaults to the context's project).") var project: String?

            func validate() throws {
                if volume != nil && project != nil { throw ValidationError("Choose a volume or --project.") }
            }

            func run() async throws {
                try await runHandlingCLIErrors {
                    let env = try CLIEnvironment.resolve(global)
                    let client = env.makeClient()
                    let snapshots = try await paging.collect(id: { $0.id }) { limit, offset in
                        let page: Components.Schemas.VolumeSnapshotListPage
                        if let volume {
                            page = try await client.listVolumeSnapshots(
                                path: .init(volumeId: volume),
                                query: .init(filter: filters.query, limit: limit, offset: offset)
                            ).ok.body.json
                        } else {
                            page = try await client.listProjectVolumeSnapshots(
                                query: .init(
                                    filter: filters.query, projectId: try resolveProject(project, environment: env),
                                    limit: limit,
                                    offset: offset)
                            ).ok.body.json
                        }
                        return (page.items, page.total, page.offset)
                    }
                    try printResult(snapshots, format: global.output) {
                        var table = TextTable(headers: [
                            "id", "name", "volume", "status", "size", "exported", "expires", "created", "error",
                        ])
                        for snapshot in snapshots {
                            table.addRow([
                                snapshot.id ?? "", snapshot.name, snapshot.volumeId ?? "", snapshot.status.rawValue,
                                snapshot.sizeFormatted, formatDate(snapshot.exportedAt), formatDate(snapshot.expiresAt),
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
                abstract: "Snapshot a volume. Detach local volumes first. Ceph snapshots are crash consistent.")
            @OptionGroup private var options: MutationOptions
            @OptionGroup var metadataOptions: NewMetadataOptions
            @Argument(help: "Volume id.") var volume: String
            @Option(name: .long, help: "Snapshot name.") var name: String
            @Option(name: .long, help: "Snapshot description.") var description: String?
            @Option(name: .long, help: "Retention time in seconds.") var ttl: Int?

            func run() async throws {
                try await options.perform { client in
                    let result = try await client.createVolumeSnapshot(
                        path: .init(volumeId: volume),
                        body: .json(
                            .init(
                                name: name, description: description, labels: try metadataOptions.labels,
                                annotations: try metadataOptions.annotations, ttlSeconds: ttl))
                    ).accepted.body.json
                    return (result.mutationId, result.resource.id, "Snapshot \(result.resource.id ?? "") created.")
                }
            }
        }

        struct Restore: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Replace a volume's contents with a snapshot. Later writes will be lost.")
            @OptionGroup private var options: MutationOptions
            @Argument(help: "Volume id.") var volume: String
            @Argument(help: "Snapshot id.") var snapshot: String

            func run() async throws {
                try await options.perform { client in
                    let result = try await client.restoreVolumeSnapshot(
                        path: .init(volumeId: volume, snapshotId: snapshot)
                    ).accepted.body.json
                    return (result.mutationId, volume, "Volume \(volume) restored from \(snapshot).")
                }
            }
        }

        struct Export: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Copy a volume snapshot to project storage for use with 'volume create --source-snapshot'.")
            @OptionGroup private var options: MutationOptions
            @Argument(help: "Volume id.") var volume: String
            @Argument(help: "Snapshot id.") var snapshot: String

            func run() async throws {
                try await options.perform { client in
                    let result = try await client.exportVolumeSnapshot(
                        path: .init(volumeId: volume, snapshotId: snapshot)
                    ).accepted.body.json
                    return (result.mutationId, snapshot, "Snapshot \(snapshot) exported.")
                }
            }
        }

        struct Delete: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Delete a volume snapshot and its export.")
            @OptionGroup private var options: MutationOptions
            @Argument(help: "Volume id.") var volume: String
            @Argument(help: "Snapshot id.") var snapshot: String

            func run() async throws {
                try await options.perform { client in
                    let result = try await client.deleteVolumeSnapshot(
                        path: .init(volumeId: volume, snapshotId: snapshot)
                    ).accepted.body.json
                    return (result.mutationId, snapshot, "Snapshot \(snapshot) deleted.")
                }
            }
        }
    }
}
