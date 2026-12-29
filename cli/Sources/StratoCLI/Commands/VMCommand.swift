import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct VMCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vm",
        abstract: "Manage virtual machines.",
        subcommands: [
            List.self, Get.self, Create.self, Delete.self,
            CPUTypes.self, SetCPUType.self, GuestConfiguration.self, Start.self, Stop.self, Reboot.self, Pause.self,
            Resume.self,
            Migrate.self, Migrations.self, CancelMigration.self, Exec.self, Run.self,
            RunResults.self, Update.self, Logs.self, Status.self, OperationsHistory.self, RetryPlacement.self,
            Interfaces.self, Metadata.self, Sessions.self, Snapshot.self, LabelsCommand<VMMetadataTarget>.self,
            Buckets.self,
        ],
        defaultSubcommand: List.self
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List virtual machines.")

        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Filter by organization id.", transform: listFilterID) var org: String?

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let client = environment.makeClient()
                let vms: [Components.Schemas.VMDetail]
                if paging.offset == 0 && paging.limit == nil {
                    vms = try await collectCursorItems { cursor in
                        let page = try await client.listVMs(
                            query: .init(
                                filter: filters.query, organizationId: org, limit: listPageLimit, cursor: cursor)
                        ).ok.body.json
                        guard page.total == nil && page.offset == nil else {
                            throw CLIError.unexpectedResponse("Expected cursor-based VM pagination.")
                        }
                        return (page.items, page.nextCursor)
                    }
                } else {
                    vms = try await paging.collect(id: { $0.id }) { limit, offset in
                        let page = try await client.listVMs(
                            query: .init(filter: filters.query, organizationId: org, limit: limit, offset: offset)
                        ).ok.body.json
                        return (page.items, page.total, page.offset)
                    }
                }
                try printResult(vms, format: global.output) {
                    var table = TextTable(headers: ["id", "name", "status", "cpu", "memory", "disk", "created"])
                    for vm in vms {
                        table.addRow([
                            vm.id ?? "", vm.name, vm.status.rawValue,
                            String(vm.cpu), vm.memoryFormatted, vm.diskFormatted,
                            formatDate(vm.createdAt),
                        ])
                    }
                    return table
                }
            }
        }
    }

    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show one virtual machine.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "VM id.")
        var id: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let vm = try await environment.makeClient().getVM(path: .init(vmID: id)).ok.body.json
                try printResult(vm, format: global.output) {
                    var table = TextTable(headers: ["field", "value"])
                    table.addRow(["id", vm.id ?? ""])
                    table.addRow(["name", vm.name])
                    table.addRow(["description", vm.description])
                    table.addRow(["status", vm.status.rawValue])
                    table.addRow(["image", vm.image])
                    table.addRow(["project", vm.projectId ?? ""])
                    table.addRow(["cpu", String(vm.cpu)])
                    table.addRow(["cpu type", vm.cpuType ?? "host"])
                    table.addRow(["memory", vm.memoryFormatted])
                    table.addRow(["disk", vm.diskFormatted])
                    table.addRow([
                        "resource class",
                        resourceClassSummary(
                            kind: vm.resourceClassKind?.rawValue, reservation: vm.admittedReservation,
                            effectiveMemoryBytes: vm.effectiveMemoryReservationBytes),
                    ])
                    table.addRow(["metadata source", vm.metadataSource?.value1.rawValue ?? "iso"])
                    table.addRow([
                        "Strato guest agent",
                        vm.guestAgentEnabled == true
                            ? "Enabled (recreation required to change)" : "Disabled (recreation required to change)",
                    ])
                    let observation = vm.guestAgentObservation
                    let recent =
                        observation.map { $0.checkedAt }
                        .map {
                            let age = Date().timeIntervalSince($0); return age >= -5 && age < 90
                        } ?? false
                    let reachability =
                        vm.guestAgentEnabled != true
                        ? "Not enabled"
                        : vm.status.rawValue != "Running"
                            ? "Not running"
                            : !recent ? "Unknown" : observation?.reachable == true ? "Reachable" : "Unreachable"
                    table.addRow(["guest-agent reachability", reachability])
                    table.addRow(["identity daemon", identityDaemonState(of: vm, now: Date())])
                    table.addRow(["labels", formatMetadata(vm.labels?.additionalProperties)])
                    table.addRow(["annotations", formatMetadata(vm.annotations?.additionalProperties)])
                    table.addRow(["created", formatDate(vm.createdAt)])
                    return table
                }
            }
        }
    }

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Create a virtual machine.")

        @OptionGroup var global: GlobalOptions
        @OptionGroup var metadataOptions: NewMetadataOptions

        @Argument(help: "VM name.")
        var name: String

        @Option(name: .long, help: "Image id to boot from.")
        var image: String

        @Option(name: .long, help: "Project id (defaults to the context's project).")
        var project: String?

        @Option(name: .long, help: "Environment name.")
        var environment: String?

        @Option(name: .long, help: "Description.")
        var description: String?

        @Option(name: .long, help: "Boot storage pool id from 'strato volume pools'. Use Ceph for live migration.")
        var pool: String?
        @Option(name: .long, help: "DNS label for this VM.") var hostname: String?
        @Option(name: .long, help: "Online vCPU growth ceiling.") var maxCpu: Int?
        @Option(name: .long, help: "Online memory growth ceiling in bytes.") var maxMemory: Int64?
        @Option(name: .long, help: "Direct boot kernel command line.") var cmdline: String?
        @Option(name: .long, help: "Cloud-init user data file (up to 64 KiB).") var userDataFile: String?
        @Option(name: .long, help: "Hypervisor: qemu, firecracker or apple_virtualization.") var hypervisor: String?
        @Flag(name: .long, inversion: .prefixedNo, help: "Use Secure Boot.") var secureBoot: Bool?
        @Flag(name: .long, inversion: .prefixedNo, help: "Add a virtual TPM.") var tpm: Bool?
        @Flag(name: .long, inversion: .prefixedNo, help: "Enable the graphics console.") var graphicsConsole: Bool?
        @Flag(
            name: .long, inversion: .prefixedNo,
            help: "Enable instance metadata. For x86 QEMU, pair --no-metadata with --metadata-source iso.")
        var metadata: Bool?

        @Option(name: .long, help: "vCPU count.")
        var cpu: Int?

        @Option(
            name: .long, help: "Resource class site UUID; use with --resource-class-id. Omit both for guaranteed.")
        var resourceClassSite: String?

        @Option(name: .long, help: "Class UUID, from `strato resource-class list`.")
        var resourceClassId: String?

        @Option(name: .long, help: "Memory in bytes.")
        var memory: Int64?

        @Option(name: .long, help: "Disk in bytes.")
        var disk: Int64?

        @Option(name: .long, help: "Logical network UUID. Choose this, --network-name or --network-interfaces.")
        var network: String?

        @Option(name: .long, help: "Logical network name in the VM's project.")
        var networkName: String?

        @Option(name: .long, help: "Security group UUID for the single network. Repeat for up to five groups.")
        var securityGroup: [String] = []

        @Option(
            name: .long,
            help: """
                JSON array of 1–8 NICs, up to 64 KiB. Each needs networkId or networkName, \
                plus optional securityGroupIds and mtu.
                """)
        var networkInterfaces: String?

        @Option(name: .long, help: "Path to an SSH public key to authorize in the guest.")
        var sshKeyFile: String?

        @Flag(
            name: .long,
            help:
                "Install Strato’s root exec daemon at first boot (Linux/QEMU with cloud-init and systemd). Off by default; existing VMs require recreation. No automatic updates."
        )
        var guestAgent = false

        @Flag(
            name: .long,
            help:
                "Install Strato’s identity daemon at first boot, so that programs in the VM can get its SPIFFE certificate (Linux/QEMU with cloud-init and systemd). Off by default; existing VMs require recreation. No automatic updates."
        )
        var guestIdentity = false

        @Option(name: .long, help: "Guest bootstrap source: iso or imds (x86 QEMU default: imds).")
        var metadataSource: String?

        @Option(
            name: .long,
            help: "QEMU block mode for the boot volume: conservative, direct, or cached-shared.")
        var blockMode: String?

        @Option(
            name: .long,
            help:
                "CPU the guest sees: a portable level (x86-64-v2, x86-64-v3, x86-64-v4), a QEMU model such as EPYC-Milan, or host. `strato vm cpu-types` lists them."
        )
        var cpuType: String?

        @Flag(name: .long, help: "Return immediately instead of waiting for the operation.")
        var noWait = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let networking = try VMNetworkInput(
                    id: network, name: networkName, securityGroups: securityGroup, file: networkInterfaces)
                let env = try CLIEnvironment.resolve(global)
                let client = env.makeClient()
                let requestedBlockMode = try parseVolumeBlockMode(blockMode)

                var sshPublicKey: String?
                if let sshKeyFile {
                    sshPublicKey = try String(contentsOfFile: sshKeyFile, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }

                let guestBootstrapSource: Components.Schemas.CreateVMRequest.MetadataSourcePayload?
                if let metadataSource {
                    guard
                        let source = Components.Schemas.MetadataSource(
                            rawValue: metadataSource.lowercased())
                    else {
                        throw CLIError.config(
                            "Invalid --metadata-source value '\(metadataSource)'. Accepted values: iso, imds.")
                    }
                    guestBootstrapSource = .init(value1: source)
                } else {
                    guestBootstrapSource = nil
                }

                let type = try hypervisor.map { value in
                    guard let type = Components.Schemas.HypervisorType(rawValue: value) else {
                        throw CLIError.config("--hypervisor must be qemu, firecracker or apple_virtualization.")
                    }
                    return type
                }
                let userData = try userDataFile.map { path in
                    let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
                    defer { try? file.close() }
                    let data = try file.read(upToCount: 65537) ?? Data()
                    guard data.count <= 65536, let text = String(data: data, encoding: .utf8) else {
                        throw CLIError.config("User data must be UTF-8, up to 64 KiB.")
                    }
                    return text
                }
                let accepted = try await client.createVM(
                    body: .json(
                        .init(
                            resourceClass: try parseResourceClassReference(
                                site: resourceClassSite, classID: resourceClassId),
                            name: name, hostname: hostname, description: description,
                            labels: try metadataOptions.labels, annotations: try metadataOptions.annotations,
                            imageId: image,
                            projectId: try resolveProject(project, environment: env),
                            poolId: pool, blockMode: requestedBlockMode,
                            environment: environment, cpu: cpu, memory: memory, disk: disk,
                            maxCpu: maxCpu, maxMemory: maxMemory, cmdline: cmdline,
                            networkId: networking.single?.networkId, networkName: networking.single?.networkName,
                            networkInterfaces: networking.interfaces, sshPublicKey: sshPublicKey,
                            userData: userData, hypervisorType: type, secureBoot: secureBoot, tpm: tpm,
                            guestAgentEnabled: guestAgent, guestIdentityEnabled: guestIdentity,
                            cpuType: cpuType, graphicsConsole: graphicsConsole,
                            securityGroupIds: networking.single?.securityGroupIds,
                            metadataEnabled: metadata, metadataSource: guestBootstrapSource))
                ).accepted.body.json
                try await handleMutation(
                    AcceptedMutation(id: accepted.mutationId), client: client, noWait: noWait,
                    format: global.output, successMessage: "VM '\(name)' created.", resourceID: accepted.resource.id)
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a virtual machine.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "VM id.")
        var id: String

        @Flag(name: .long, help: "Return immediately instead of waiting for the operation.")
        var noWait = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let env = try CLIEnvironment.resolve(global)
                let client = env.makeClient()
                let accepted = try await client.deleteVM(path: .init(vmID: id)).accepted.body.json
                try await handleMutation(
                    AcceptedMutation(id: accepted.mutationId), client: client, noWait: noWait,
                    format: global.output, successMessage: "VM \(id) deleted.")
            }
        }
    }
}

extension VMCommand {
    struct Start: ResourceActionCommand {
        static let configuration = CommandConfiguration(abstract: "Start a virtual machine.")
        static let resourceLabel = "VM"
        static let action: ResourceAction = {
            AcceptedMutation(id: try await $0.startVM(path: .init(vmID: $1)).accepted.body.json.mutationId)
        }
        static let pastTense = "started"
        @OptionGroup var global: GlobalOptions
        @Argument(help: "VM id.") var id: String
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false
    }

    struct Stop: ResourceActionCommand {
        static let configuration = CommandConfiguration(abstract: "Stop a virtual machine.")
        static let resourceLabel = "VM"
        static let action: ResourceAction = {
            AcceptedMutation(id: try await $0.stopVM(path: .init(vmID: $1)).accepted.body.json.mutationId)
        }
        static let pastTense = "stopped"
        @OptionGroup var global: GlobalOptions
        @Argument(help: "VM id.") var id: String
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false
    }

    struct Reboot: ResourceActionCommand {
        static let configuration = CommandConfiguration(abstract: "Reboot a virtual machine.")
        static let resourceLabel = "VM"
        static let action: ResourceAction = {
            AcceptedMutation(
                id: try await $0.restartVM(path: .init(vmID: $1)).accepted.body.json.mutationId)
        }
        static let pastTense = "rebooted"
        @OptionGroup var global: GlobalOptions
        @Argument(help: "VM id.") var id: String
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false
    }

    struct Pause: ResourceActionCommand {
        static let configuration = CommandConfiguration(abstract: "Pause a virtual machine.")
        static let resourceLabel = "VM"
        static let action: ResourceAction = {
            AcceptedMutation(id: try await $0.pauseVM(path: .init(vmID: $1)).accepted.body.json.mutationId)
        }
        static let pastTense = "paused"
        @OptionGroup var global: GlobalOptions
        @Argument(help: "VM id.") var id: String
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false
    }

    struct Resume: ResourceActionCommand {
        static let configuration = CommandConfiguration(abstract: "Resume a paused virtual machine.")
        static let resourceLabel = "VM"
        static let action: ResourceAction = {
            AcceptedMutation(id: try await $0.resumeVM(path: .init(vmID: $1)).accepted.body.json.mutationId)
        }
        static let pastTense = "resumed"
        @OptionGroup var global: GlobalOptions
        @Argument(help: "VM id.") var id: String
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false
    }
}

/// Whether the VM's host hears from the identity daemon, for `strato vm get`.
func identityDaemonState(of vm: Components.Schemas.VMDetail, now: Date) -> String {
    guard vm.guestIdentityEnabled == true else { return "Not installed (recreation required to change)" }
    guard vm.status == .running else { return "Not running" }
    guard let observation = vm.guestIdentityObservation else { return "Unknown" }
    let age = now.timeIntervalSince(observation.checkedAt)
    guard age >= -5, age < 90 else { return "Unknown" }
    switch observation.daemon {
    case .connected: return observation.daemonVersion.map { "Connected (version \($0))" } ?? "Connected"
    case .absent: return "Not connected"
    case .incompatible: return "Incompatible with this host"
    case .unknown: return "Unknown"
    }
}
