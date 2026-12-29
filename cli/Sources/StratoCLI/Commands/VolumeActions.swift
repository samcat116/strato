import ArgumentParser
import StratoAPIClient
import StratoCLICore

extension VolumeCommand {
    struct Pools: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List storage pools available to a project.")
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "Project id (defaults to the context's project).") var project: String?

        func run() async throws {
            try await runHandlingCLIErrors {
                let env = try CLIEnvironment.resolve(global)
                let pools = try await env.makeClient().listProjectStoragePools(
                    path: .init(projectID: try resolveProject(project, environment: env))
                ).ok.body.json
                try printResult(pools, format: global.output) {
                    var table = TextTable(headers: ["id", "name", "mode", "site", "capacity", "accepting storage"])
                    for pool in pools {
                        table.addRow([
                            pool.id ?? "", pool.name, pool.mode.rawValue, pool.siteId ?? "",
                            pool.clusterCapacity?.value1.state.rawValue ?? "",
                            pool.clusterCapacity.map { $0.value1.acceptsNewStorage ? "yes" : "no" } ?? "",
                        ])
                    }
                    return table
                }
            }
        }
    }

    struct Update: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Change volume metadata.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Volume id.") var id: String
        @Option(name: .long, help: "New name.") var name: String?
        @Option(name: .long, help: "New description.") var description: String?

        func run() async throws {
            try await runHandlingCLIErrors {
                guard name != nil || description != nil else { throw ValidationError("Pass --name or --description.") }
                let volume = try await CLIEnvironment.resolve(global).makeClient().updateVolume(
                    path: .init(volumeId: id), body: .json(.init(name: name, description: description))
                ).ok.body.json
                try printResult(volume, format: global.output) {
                    var table = TextTable(headers: ["id", "name", "description"])
                    table.addRow([volume.id ?? id, volume.name, volume.description])
                    return table
                }
            }
        }
    }

    struct Attach: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Attach a volume to a VM.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Volume id.") var id: String
        @Option(name: .long, help: "VM id.") var vm: String
        @Option(name: .long, help: "Stable device identifier, e.g. disk1.") var deviceName: String?
        @Option(name: .long, help: "Boot priority, lowest first.") var bootOrder: Int?
        @Flag(name: .long, help: "Make the device read-only.") var readOnly = false
        @Option(name: .long, help: "QEMU block mode: conservative, direct, or cached-shared.") var blockMode: String?
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let client = try CLIEnvironment.resolve(global).makeClient()
                let result = try await client.attachVolume(
                    path: .init(volumeId: id),
                    body: .json(
                        .init(
                            vmId: vm, deviceName: deviceName, bootOrder: bootOrder, readonly: readOnly,
                            blockMode: try parseVolumeBlockMode(blockMode).map { .init(value1: $0) }))
                ).accepted.body.json
                try await handleMutation(
                    .init(id: result.mutationId), client: client, noWait: noWait, format: global.output,
                    successMessage: "Volume \(id) attached to VM \(vm).")
            }
        }
    }

    struct Detach: ResourceActionCommand {
        static let configuration = CommandConfiguration(abstract: "Detach a volume from its VM.")
        static let resourceLabel = "Volume"
        static let action: ResourceAction = {
            AcceptedMutation(id: try await $0.detachVolume(path: .init(volumeId: $1)).accepted.body.json.mutationId)
        }
        static let pastTense = "detached"
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Volume id.") var id: String
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false
    }

    struct Resize: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Grow a volume.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Volume id.") var id: String
        @Option(name: .long, help: "New total size in GiB.") var size: Int
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false

        func run() async throws {
            try await runHandlingCLIErrors {
                guard size > 0 else { throw ValidationError("--size must be positive.") }
                let client = try CLIEnvironment.resolve(global).makeClient()
                let result = try await client.resizeVolume(
                    path: .init(volumeId: id), body: .json(.init(sizeGB: size))
                ).accepted.body.json
                try await handleMutation(
                    .init(id: result.mutationId), client: client, noWait: noWait, format: global.output,
                    successMessage: "Volume \(id) resized to \(size) GiB.")
            }
        }
    }

    struct IOLimits: ParsableArguments {
        @Option(name: .long, help: "Combined read/write operations per second.") var iops: Int64?
        @Option(name: .long, help: "Combined read/write bytes per second.") var bps: Int64?

        func validate() throws {
            guard (iops ?? 1) > 0 && (bps ?? 1) > 0 else { throw ValidationError("I/O limits must be positive.") }
        }
    }

    struct SetIOLimits: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "set-io-limits", abstract: "Replace both volume I/O limits. An omitted limit is cleared.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Volume id.") var id: String
        @OptionGroup var limits: IOLimits
        @Flag(name: .long, help: "Clear both limits.") var clear = false
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false

        func validate() throws {
            guard clear == (limits.iops == nil && limits.bps == nil) else {
                throw ValidationError("Pass one or both limits, or --clear alone.")
            }
        }

        func run() async throws {
            try await runHandlingCLIErrors {
                let client = try CLIEnvironment.resolve(global).makeClient()
                let result = try await client.setVolumeIOLimits(
                    path: .init(volumeId: id), body: .json(.init(iopsTotal: limits.iops, bpsTotal: limits.bps))
                ).accepted.body.json
                try await handleMutation(
                    .init(id: result.mutationId), client: client, noWait: noWait, format: global.output,
                    successMessage: "Volume \(id) I/O limits updated.")
            }
        }
    }

    struct Clone: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Clone a volume into a new volume.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var metadataOptions: NewMetadataOptions
        @Argument(help: "Source volume id.") var id: String
        @Option(name: .long, help: "New volume name.") var name: String
        @Option(name: .long, help: "New volume description.") var description: String?
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let client = try CLIEnvironment.resolve(global).makeClient()
                let result = try await client.cloneVolume(
                    path: .init(volumeId: id),
                    body: .json(
                        .init(
                            name: name, description: description, labels: try metadataOptions.labels,
                            annotations: try metadataOptions.annotations))
                ).accepted.body.json
                try await handleMutation(
                    .init(id: result.mutationId), client: client, noWait: noWait, format: global.output,
                    successMessage: "Volume '\(name)' cloned (\(result.resource.id ?? "")).",
                    resourceID: result.resource.id)
            }
        }
    }
}
