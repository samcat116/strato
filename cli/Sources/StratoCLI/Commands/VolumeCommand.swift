import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct VolumeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "volume",
        abstract: "Manage storage volumes.",
        subcommands: [
            List.self, Get.self, Create.self, Update.self, Delete.self, Pools.self, Attach.self, Detach.self,
            Resize.self, SetIOLimits.self, Clone.self, Snapshot.self, LabelsCommand<VolumeMetadataTarget>.self,
        ],
        defaultSubcommand: List.self
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List volumes.")

        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Filter by project id.", transform: listFilterID) var project: String?
        @Option(name: .long, help: "Filter by volume status.", transform: listFilterValue)
        var status: Components.Schemas.VolumeStatus?
        @Option(name: .long, help: "Filter by volume type (boot or data).", transform: listFilterValue)
        var type: Components.Schemas.VolumeType?

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let client = environment.makeClient()
                let volumes = try await paging.collect(id: { $0.id }) { limit, offset in
                    let page = try await client.listVolumes(
                        query: .init(
                            filter: filters.query, projectId: project, status: status, _type: type, limit: limit,
                            offset: offset)
                    ).ok.body.json
                    return (page.items, page.total, page.offset)
                }
                try printResult(volumes, format: global.output) {
                    var table = TextTable(headers: [
                        "id", "name", "requested size", "observed size", "type", "status", "converged",
                        "attached vm", "last error",
                    ])
                    for volume in volumes {
                        table.addRow([
                            volume.id ?? "", volume.name,
                            volume.sizeFormatted, volume.observedSizeFormatted ?? "unknown", volume.volumeType.rawValue,
                            volume.status.rawValue, volume.conditions.converged ? "yes" : "no", volume.vmId ?? "",
                            volume.conditions.degraded?.value1.reason ?? volume.errorMessage ?? "",
                        ])
                    }
                    return table
                }
            }
        }
    }

    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show one volume.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Volume id.")
        var id: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let volume = try await environment.makeClient()
                    .getVolume(path: .init(volumeId: id)).ok.body.json
                try printResult(volume, format: global.output) {
                    var table = TextTable(headers: ["field", "value"])
                    table.addRow(["id", volume.id ?? ""])
                    table.addRow(["name", volume.name])
                    table.addRow(["description", volume.description])
                    table.addRow(["requested size", volume.sizeFormatted])
                    table.addRow(["observed size", volume.observedSizeFormatted ?? "unknown"])
                    table.addRow(["pool", volume.poolId ?? ""])
                    table.addRow(["pool mode", volume.poolMode?.value1.rawValue ?? ""])
                    let requested = volume.ioLimits?.value1
                    let applied = volume.appliedIOLimits?.value1
                    table.addRow(["requested IOPS limit", requested?.iopsTotal.map(String.init) ?? "uncapped"])
                    table.addRow(["applied IOPS limit", applied?.iopsTotal.map(String.init) ?? "none reported"])
                    table.addRow(["requested bytes/s limit", requested?.bpsTotal.map(String.init) ?? "uncapped"])
                    table.addRow(["applied bytes/s limit", applied?.bpsTotal.map(String.init) ?? "none reported"])
                    table.addRow(["format", volume.format.rawValue])
                    table.addRow(["type", volume.volumeType.rawValue])
                    table.addRow(["status", volume.status.rawValue])
                    table.addRow(["converged", volume.conditions.converged ? "yes" : "no"])
                    table.addRow(["last error", volume.conditions.degraded?.value1.reason ?? volume.errorMessage ?? ""])
                    table.addRow(["attached vm", volume.vmId ?? ""])
                    table.addRow(["device name", volume.deviceName ?? ""])
                    table.addRow(["block mode", volume.blockMode.rawValue])
                    if let policy = volume.appliedBlockPolicy?.value1 {
                        table.addRow(["block policy active", String(policy.active)])
                        table.addRow(["block cache", policy.cacheMode?.rawValue ?? "default"])
                        table.addRow(["block I/O", policy.ioMode?.rawValue ?? "default"])
                        table.addRow(["discard", String(policy.discard)])
                        table.addRow(["non-rotational", String(policy.nonRotational)])
                        table.addRow(["block queues", policy.queueCount.map(String.init) ?? ""])
                        table.addRow(["block fallback", policy.fallbackReason ?? ""])
                    }
                    table.addRow(["labels", formatMetadata(volume.labels?.additionalProperties)])
                    table.addRow(["annotations", formatMetadata(volume.annotations?.additionalProperties)])
                    table.addRow(["created", formatDate(volume.createdAt)])
                    return table
                }
            }
        }
    }

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Create a volume.")

        @OptionGroup var global: GlobalOptions
        @OptionGroup var metadataOptions: NewMetadataOptions

        @Argument(help: "Volume name.")
        var name: String

        @Option(name: .long, help: "Size in GiB.")
        var size: Int

        @Option(name: .long, help: "Project id (defaults to the context's project).")
        var project: String?

        @Option(name: .long, help: "Description.")
        var description: String?

        @Option(name: .long, help: "Pool id from 'strato volume pools'. Defaults to local storage.")
        var pool: String?
        @Option(name: .long, help: "Project environment name.")
        var environment: String?
        @Option(name: .long, help: "Disk format: qcow2 or raw. Ceph requires raw.", transform: listFilterValue)
        var format: Components.Schemas.VolumeFormat?
        @Option(name: .long, help: "Volume type: data. VM creation manages boot volumes.", transform: listFilterValue)
        var type: Components.Schemas.VolumeType?
        @Option(name: .long, help: "Source image id.")
        var sourceImage: String?
        @Option(name: .long, help: "Exported source snapshot id.")
        var sourceSnapshot: String?
        @OptionGroup var limits: IOLimits

        func validate() throws {
            guard size > 0 else { throw ValidationError("--size must be positive.") }
            if type == .boot { throw ValidationError("Use 'strato vm create' to create a boot volume.") }
            if sourceImage != nil && sourceSnapshot != nil {
                throw ValidationError("Choose either --source-image or --source-snapshot.")
            }
        }

        @Option(
            name: .long,
            help: "QEMU block mode: conservative, direct, or cached-shared.")
        var blockMode: String?

        @Flag(name: .long, help: "Return immediately instead of waiting for the volume to converge.")
        var noWait = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let env = try CLIEnvironment.resolve(global)
                let client = env.makeClient()
                let requestedBlockMode = try parseVolumeBlockMode(blockMode)
                // Accepted, not created: the agent still has to place and
                // materialize it (backend STR-148).
                let accepted = try await client.createVolume(
                    body: .json(
                        .init(
                            name: name, description: description, labels: try metadataOptions.labels,
                            annotations: try metadataOptions.annotations,
                            projectId: try resolveProject(project, environment: env), poolId: pool,
                            environment: environment, sizeGB: size,
                            format: format, volumeType: type,
                            sourceImageId: sourceImage, sourceSnapshotId: sourceSnapshot,
                            iopsTotal: limits.iops, bpsTotal: limits.bps,
                            blockMode: requestedBlockMode))
                ).accepted.body.json
                try await handleMutation(
                    AcceptedMutation(id: accepted.mutationId), client: client, noWait: noWait,
                    format: global.output,
                    successMessage: "Volume '\(name)' created (\(accepted.resource.id ?? "")).",
                    resourceID: accepted.resource.id)
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a volume.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Volume id.")
        var id: String

        @Option(name: .long, help: "Abandon the only local copy on this force-offline agent UUID. Data will be lost.")
        var lostAgentId: String?

        @Flag(name: .long, help: "Return immediately instead of waiting for the volume to be removed.")
        var noWait = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let env = try CLIEnvironment.resolve(global)
                let client = env.makeClient()
                // A delete's success is the row's absence, so it is followed
                // through the operations façade with the mutation id rather
                // than by refetching the volume (backend STR-148).
                let accepted = try await client.deleteVolume(
                    path: .init(volumeId: id), query: .init(lostAgentId: lostAgentId)
                ).accepted.body.json
                try await handleMutation(
                    AcceptedMutation(id: accepted.mutationId), client: client, noWait: noWait,
                    format: global.output, successMessage: "Volume \(id) deleted.")
            }
        }
    }
}
