import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension VMCommand {
    struct Update: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Change virtual machine settings.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "VM id.") var id: String
        @Option(name: .long, help: "New VM name.") var name: String?
        @Option(name: .long, help: "New DNS label.") var hostname: String?
        @Option(name: .long, help: "New description.") var description: String?
        @Option(name: .long, help: "Number of vCPUs.") var cpu: Int?
        @Option(name: .long, help: "Memory in bytes.") var memory: Int64?
        @Option(name: .long, help: "Target guest memory in bytes.") var balloonTarget: Int64?
        @Flag(name: .long, help: "Clear the balloon target and return the full memory grant to the guest.")
        var clearBalloonTarget = false
        @Option(name: .long, help: "CPU type for the next start.") var cpuType: String?
        @Flag(name: .long, inversion: .prefixedNo, help: "Enable instance metadata.") var metadata: Bool?
        @Flag(name: .long, help: "Return immediately if the server accepts an online resize.") var noWait = false

        func validate() throws {
            if clearBalloonTarget && balloonTarget != nil {
                throw ValidationError("--clear-balloon-target cannot be combined with --balloon-target.")
            }
        }

        func run() async throws {
            try await runHandlingCLIErrors {
                typealias Request = Components.Schemas.UpdateVMRequest
                let change = Request(
                    name: name, hostname: hostname, description: description, cpu: cpu, memory: memory,
                    balloonTarget: balloonTarget, cpuType: cpuType, metadataEnabled: metadata)
                guard change != .init() || clearBalloonTarget else {
                    throw CLIError.config("Specify at least one setting to update.")
                }
                // The generated encoder omits nil, which leaves an existing balloon target unchanged.
                let client = try CLIEnvironment.resolve(global).makeClient(
                    explicitNulls: clearBalloonTarget ? [Request.CodingKeys.balloonTarget.rawValue] : [])
                let response = try await client.updateVM(path: .init(vmID: id), body: .json(change))
                switch response {
                case .ok(let updated):
                    let vm = try updated.body.json
                    switch global.output {
                    case .json: print(try renderJSON(vm))
                    case .table: print(try resourceTable(vm).render())
                    }
                case .accepted(let receipt):
                    let accepted = try receipt.body.json
                    try await handleMutation(
                        AcceptedMutation(id: accepted.mutationId), client: client, noWait: noWait,
                        format: global.output, successMessage: "VM \(id) resized.", resourceID: id)
                default:
                    throw CLIError.unexpectedResponse("Expected an updated VM or an accepted resize.")
                }
            }
        }
    }

    struct RetryPlacement: ResourceActionCommand {
        static let configuration = CommandConfiguration(
            commandName: "retry-placement", abstract: "Retry a failed VM placement.")
        static let resourceLabel = "VM"
        static let action: ResourceAction = {
            AcceptedMutation(id: try await $0.retryVMPlacement(path: .init(vmID: $1)).accepted.body.json.mutationId)
        }
        static let pastTense = "placed"
        @OptionGroup var global: GlobalOptions
        @Argument(help: "VM id.") var id: String
        @Flag(name: .long, help: "Return the operation id immediately.") var noWait = false
    }

    struct Metadata: APIResultCommand {
        static let configuration = CommandConfiguration(
            abstract: "Patch guest-visible metadata. Only supplied fields are changed.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "VM id.") var id: String
        @Option(
            name: .long,
            help: "PatchVMMetadataRequest JSON file. Optional fields include annotations, sshAuthorizedKeys.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> Components.Schemas.VMDetail {
            try await client.patchVMMetadata(path: .init(vmID: id), body: .json(requestDocument(file))).ok.body.json
        }
    }

    struct Interfaces: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage VM network interfaces.",
            subcommands: [List.self, Attach.self, Detach.self, Retry.self], defaultSubcommand: List.self)

        struct List: APIResultCommand {
            static let configuration = CommandConfiguration(abstract: "List VM network interfaces.")
            @OptionGroup var global: GlobalOptions
            @Argument(help: "VM id.") var id: String
            func request(_ client: any APIProtocol) async throws -> some Encodable {
                try await client.listVMNetworkInterfaces(path: .init(vmID: id)).ok.body.json
            }
        }

        struct Attach: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Attach a new VM network interface.")
            @OptionGroup var global: GlobalOptions
            @Argument(help: "VM id.") var id: String
            @Option(name: .long, help: "Network UUID.") var network: String?
            @Option(name: .long, help: "Network name.") var networkName: String?
            @Option(name: .long, help: "Security group id. Repeat for more groups.") var securityGroup: [String] = []
            @Option(name: .long, help: "Interface MTU.") var mtu: Int?
            @Flag(name: .long, help: "Return the operation id immediately.") var noWait = false

            func run() async throws {
                try await runHandlingCLIErrors {
                    let nic = Components.Schemas.CreateVMNetworkInterfaceRequest(
                        networkId: network, networkName: networkName,
                        securityGroupIds: securityGroup.isEmpty ? nil : securityGroup, mtu: mtu)
                    try VMNetworkInput.validate(nic, path: "interface")
                    let client = try CLIEnvironment.resolve(global).makeClient()
                    let result = try await client.attachVMNetworkInterface(
                        path: .init(vmID: id), body: .json(nic)
                    ).accepted.body.json
                    try await handleMutation(
                        AcceptedMutation(id: result.mutationId), client: client,
                        noWait: noWait, format: global.output, successMessage: "Interface attached to VM \(id).")
                }
            }
        }

        struct Detach: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Detach a VM network interface.")
            @OptionGroup var options: InterfaceOptions
            func run() async throws {
                try await options.apply { client in
                    try await client.detachVMNetworkInterface(
                        path: .init(vmID: options.vm, interfaceID: options.interface)
                    ).accepted.body.json
                }
            }
        }

        struct Retry: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Retry a failed interface change.")
            @OptionGroup var options: InterfaceOptions
            func run() async throws {
                try await options.apply { client in
                    try await client.retryVMNetworkInterfaceMutation(
                        path: .init(vmID: options.vm, interfaceID: options.interface)
                    ).accepted.body.json
                }
            }
        }

        struct InterfaceOptions: ParsableArguments {
            @OptionGroup var global: GlobalOptions
            @Argument(help: "VM id.") var vm: String
            @Argument(help: "Interface id.") var interface: String
            @Flag(name: .long, help: "Return the operation id immediately.") var noWait = false
            func apply(_ action: (any APIProtocol) async throws -> Components.Schemas.AcceptedVMMutation) async throws {
                try await runHandlingCLIErrors {
                    let client = try CLIEnvironment.resolve(global).makeClient()
                    let result = try await action(client)
                    try await handleMutation(
                        AcceptedMutation(id: result.mutationId), client: client,
                        noWait: noWait, format: global.output,
                        successMessage: "Interface change completed for VM \(vm).")
                }
            }
        }
    }

    struct Sessions: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage live VM exec sessions.",
            subcommands: [List.self, Terminate.self], defaultSubcommand: List.self)

        struct List: APIResultCommand {
            static let configuration = CommandConfiguration(abstract: "List live VM exec sessions.")
            @OptionGroup var global: GlobalOptions
            @Argument(help: "VM id.") var id: String
            func request(_ client: any APIProtocol) async throws -> some Encodable {
                try await client.listLiveVMExecSessions(path: .init(vmID: id)).ok.body.json
            }
        }

        struct Terminate: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Request termination of a live VM exec session.")
            @OptionGroup var global: GlobalOptions
            @Argument(help: "VM id.") var vm: String
            @Argument(help: "Exec session id.") var session: String
            func run() async throws {
                try await runHandlingCLIErrors {
                    _ = try await CLIEnvironment.resolve(global).makeClient().terminateVMExecSession(
                        path: .init(vmID: vm, sessionID: session)
                    ).accepted
                    try printAcknowledgment(
                        "Termination requested for \(session).",
                        ids: ["sessionId": session, "vmId": vm], format: global.output)
                }
            }
        }
    }
}

extension SandboxCommand {
    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(abstract: "Rename a sandbox or change its idle budget.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Sandbox id.") var id: String
        @Option(name: .long, help: "New name.") var name: String?
        @Option(name: .long, help: "Idle budget in seconds.") var ttl: Int?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            guard name != nil || ttl != nil else { throw CLIError.config("Specify --name or --ttl.") }
            return try await client.updateSandbox(
                path: .init(sandboxID: id), body: .json(.init(name: name, ttlSeconds: ttl))
            )
            .ok.body.json
        }
    }
}

extension VMCommand {
    struct Status: APIResultCommand {
        static let configuration = CommandConfiguration(abstract: "Show current status and convergence.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Resource id.") var id: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getVMStatus(path: .init(vmID: id)).ok.body.json
        }
    }

    struct OperationsHistory: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "operations", abstract: "List recent operations.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Resource id.") var id: String
        @Option(name: .long, help: "Maximum results, 1–100.") var limit: Int = 100
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            guard (1...100).contains(limit) else { throw CLIError.config("--limit must be between 1 and 100.") }
            return try await client.listVMOperations(path: .init(vmID: id), query: .init(limit: limit)).ok.body.json
        }
    }
}

extension SandboxCommand {
    struct Status: APIResultCommand {
        static let configuration = CommandConfiguration(abstract: "Show current status and convergence.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Resource id.") var id: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getSandboxStatus(path: .init(sandboxID: id)).ok.body.json
        }
    }

    struct OperationsHistory: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "operations", abstract: "List recent operations.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Resource id.") var id: String
        @Option(name: .long, help: "Maximum results, 1–100.") var limit: Int = 100
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            guard (1...100).contains(limit) else { throw CLIError.config("--limit must be between 1 and 100.") }
            return try await client.listSandboxOperations(path: .init(sandboxID: id), query: .init(limit: limit)).ok
                .body.json
        }
    }
}
