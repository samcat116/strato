import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct SandboxCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sandbox",
        abstract: "Manage sandboxes (OCI-image microVMs).",
        subcommands: [
            List.self, Get.self, Create.self, Delete.self, Start.self, Stop.self, Restart.self,
            Exec.self, Attach.self, Forward.self, Logs.self, Snapshot.self, Copy.self, Fork.self,
            Update.self, Status.self, OperationsHistory.self, LabelsCommand<SandboxMetadataTarget>.self,
        ],
        defaultSubcommand: List.self
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List sandboxes.")

        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Filter by organization id.", transform: listFilterID) var org: String?

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let client = environment.makeClient()
                let sandboxes = try await paging.collect(id: { $0.id }) { limit, offset in
                    let page = try await client.listSandboxes(
                        query: .init(filter: filters.query, organizationId: org, limit: limit, offset: offset)
                    ).ok.body.json
                    return (page.items, page.total, page.offset)
                }
                try printResult(sandboxes, format: global.output) {
                    var table = TextTable(headers: ["id", "name", "image", "status", "expires", "created"])
                    for sandbox in sandboxes {
                        table.addRow([
                            sandbox.id ?? "", sandbox.name, sandbox.image, sandbox.status.rawValue,
                            formatDate(sandbox.expiresAt), formatDate(sandbox.createdAt),
                        ])
                    }
                    return table
                }
            }
        }
    }

    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show one sandbox.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Sandbox id.")
        var id: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let sandbox = try await environment.makeClient()
                    .getSandbox(path: .init(sandboxID: id)).ok.body.json
                try printResult(sandbox, format: global.output) {
                    var table = TextTable(headers: ["field", "value"])
                    table.addRow(["id", sandbox.id ?? ""])
                    table.addRow(["name", sandbox.name])
                    table.addRow(["image", sandbox.image])
                    table.addRow(["status", sandbox.status.rawValue])
                    table.addRow(["environment", sandbox.environment])
                    table.addRow(["cpus", String(sandbox.cpus)])
                    table.addRow([
                        "resource class",
                        resourceClassSummary(
                            kind: sandbox.resourceClassKind?.rawValue, reservation: sandbox.admittedReservation,
                            effectiveMemoryBytes: sandbox.effectiveMemoryReservationBytes),
                    ])
                    table.addRow(["exit code", sandbox.exitCode.map(String.init) ?? ""])
                    if let suspension = sandbox.suspension {
                        table.addRow(["checkpoint", suspension.checkpointId])
                        table.addRow(["checkpoint size", formatByteCount(suspension.storageBytes)])
                        table.addRow(["checkpoint verified", suspension.verified ? "yes" : "no"])
                        table.addRow(["vmm destroyed", suspension.vmmDestroyed ? "yes" : "no"])
                        if let restore = suspension.restoreDurationMilliseconds {
                            table.addRow(["last restore", "\(restore) ms"])
                        }
                    }
                    table.addRow(["expires", formatDate(sandbox.expiresAt)])
                    table.addRow(["labels", formatMetadata(sandbox.labels?.additionalProperties)])
                    table.addRow(["annotations", formatMetadata(sandbox.annotations?.additionalProperties)])
                    table.addRow(["created", formatDate(sandbox.createdAt)])
                    return table
                }
            }
        }
    }

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Create a sandbox from an OCI image.")

        @OptionGroup var global: GlobalOptions
        @OptionGroup var metadataOptions: NewMetadataOptions

        @Argument(help: "Sandbox name.")
        var name: String

        @Option(name: .long, help: "OCI image reference, e.g. ghcr.io/acme/worker:v3.")
        var image: String

        @Option(name: .long, help: "Project id (defaults to the context's project).")
        var project: String?

        @Option(name: .long, help: "Environment name.")
        var environment: String?

        @Option(name: .long, help: "vCPU count.")
        var cpus: Int?

        @Option(
            name: .long, help: "Resource class site UUID; use with --resource-class-id. Omit both for guaranteed.")
        var resourceClassSite: String?

        @Option(name: .long, help: "Class UUID, from `strato resource-class list`.")
        var resourceClassId: String?

        @Option(name: .long, help: "Guest memory in bytes.")
        var memory: Int64?

        @Option(name: .long, help: "Root disk size in bytes, image included (10 GiB by default).")
        var disk: Int64?

        @Option(name: .long, help: "Logical network id. Omit both network options for no NIC.")
        var network: String?
        @Option(name: .long, help: "Logical network name in the project.") var networkName: String?
        @Option(name: .long, help: "Security group id for the NIC. Repeat for more groups.")
        var securityGroup: [String] = []
        @Option(name: .long, help: "Environment variable KEY=VALUE. Repeat for more variables.")
        var env: [String] = []
        @Option(name: .long, help: "Working directory in the guest.") var workdir: String?
        @Option(name: .long, parsing: .unconditionalSingleValue, help: "Entrypoint argument. Repeat in order.")
        var entrypoint: [String] = []
        @Argument(parsing: .postTerminator, help: "Override the image command with arguments after '--'.")
        var command: [String] = []

        @Option(name: .long, help: "Idle budget in seconds before auto-deletion.")
        var ttl: Int?

        @Flag(name: .long, help: "Start the sandbox too. Faster than a separate `sandbox start`.")
        var start = false

        @Flag(name: .long, help: "Return immediately instead of waiting for the operation.")
        var noWait = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let env = try CLIEnvironment.resolve(global)
                let client = env.makeClient()
                if network != nil || networkName != nil || !securityGroup.isEmpty {
                    try VMNetworkInput.validate(
                        .init(
                            networkId: network, networkName: networkName,
                            securityGroupIds: securityGroup.isEmpty ? nil : securityGroup), path: "network")
                }
                let variables = try parseGuestExecEnvironment(self.env)
                let accepted = try await client.createSandbox(
                    body: .json(
                        .init(
                            resourceClass: try parseResourceClassReference(
                                site: resourceClassSite, classID: resourceClassId),
                            name: name, labels: try metadataOptions.labels,
                            annotations: try metadataOptions.annotations, image: image,
                            projectId: try resolveProject(project, environment: env),
                            environment: environment, cpus: cpus, memory: memory, disk: disk,
                            entrypoint: entrypoint.isEmpty ? nil : entrypoint,
                            cmd: command.isEmpty ? nil : command,
                            env: variables.map { .init(additionalProperties: $0) }, workingDir: workdir,
                            ttlSeconds: ttl, networkId: network, networkName: networkName,
                            securityGroupIds: securityGroup.isEmpty ? nil : securityGroup, start: start ? true : nil))
                ).accepted.body.json
                try await handleMutation(
                    AcceptedMutation(id: accepted.mutationId), client: client, noWait: noWait,
                    format: global.output,
                    successMessage: "Sandbox '\(name)' \(start ? "created and started" : "created").",
                    resourceID: accepted.resource.id)
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a sandbox.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Sandbox id.")
        var id: String

        @Flag(name: .long, help: "Return immediately instead of waiting for the operation.")
        var noWait = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let env = try CLIEnvironment.resolve(global)
                let client = env.makeClient()
                let accepted = try await client.deleteSandbox(path: .init(sandboxID: id))
                    .accepted.body.json
                try await handleMutation(
                    AcceptedMutation(id: accepted.mutationId), client: client, noWait: noWait,
                    format: global.output, successMessage: "Sandbox \(id) deleted.")
            }
        }
    }

    struct Start: ResourceActionCommand {
        static let configuration = CommandConfiguration(abstract: "Start a sandbox.")
        static let resourceLabel = "Sandbox"
        static let action: ResourceAction = {
            AcceptedMutation(
                id: try await $0.startSandbox(path: .init(sandboxID: $1)).accepted.body.json.mutationId)
        }
        static let pastTense = "started"
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Sandbox id.") var id: String
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false
    }

    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Stop a sandbox.",
            discussion: """
                By default the sandbox is suspended when its host can checkpoint it: the agent \
                checkpoints the guest, verifies the checkpoint, then destroys the microVM, freeing \
                its host memory. Otherwise it is paused, and the microVM stays resident with its \
                memory reservation. --suspend fails instead of pausing; --pause always pauses. \
                'sandbox start' (or an exec) resumes it where it left off.
                """)

        @OptionGroup var global: GlobalOptions
        @Argument(help: "Sandbox id.") var id: String
        @Flag(name: .long, help: "Require suspension; fail instead of pausing when it can't be done.")
        var suspend = false
        @Flag(name: .long, help: "Pause instead of suspending; the microVM keeps its host memory.")
        var pause = false
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false

        func validate() throws {
            if suspend && pause { throw ValidationError("--suspend and --pause can't be combined.") }
        }

        func run() async throws {
            try await runHandlingCLIErrors {
                let env = try CLIEnvironment.resolve(global)
                let client = env.makeClient()
                let mode: SandboxStopMode = suspend ? .suspend : pause ? .pause : .automatic
                let accepted = try await requestSandboxStop(client, sandboxID: id, mode: mode)
                let outcome =
                    switch mode {
                    case .suspend: "suspended"
                    case .pause: "paused"
                    case .automatic: "stopped"
                    }
                try await handleMutation(
                    accepted, client: client, noWait: noWait,
                    format: global.output, successMessage: "Sandbox \(id) \(outcome).")
            }
        }
    }

    struct Restart: ResourceActionCommand {
        static let configuration = CommandConfiguration(abstract: "Restart a sandbox.")
        static let resourceLabel = "Sandbox"
        static let action: ResourceAction = {
            AcceptedMutation(
                id: try await $0.restartSandbox(path: .init(sandboxID: $1)).accepted.body.json.mutationId)
        }
        static let pastTense = "restarted"
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Sandbox id.") var id: String
        @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false
    }

    struct Exec: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run a non-interactive command inside a sandbox.")

        @OptionGroup var connection: ConnectionOptions

        @Argument(help: "Sandbox id.")
        var id: String

        @Option(name: .long, help: "Environment override in KEY=VALUE form; repeatable.")
        var env: [String] = []

        @Option(name: .long, help: "Working directory inside the sandbox.")
        var workdir: String?

        @Argument(parsing: .postTerminator, help: "Command and arguments to execute after '--'.")
        var command: [String] = []

        func run() async throws {
            var remoteExitCode: Int32 = 0
            try await runHandlingCLIErrors {
                guard !command.isEmpty else {
                    throw CLIError.config(
                        "Missing command. Usage: strato sandbox exec <sandbox-id> -- <command> [args...]")
                }
                let environmentOverrides = try parseGuestExecEnvironment(env)
                let environment = try CLIEnvironment.resolve(connection)
                let authenticated = environment.makeAuthenticatedSession()
                let input =
                    standardInputIsTerminal()
                    ? nil
                    : fileHandleDataStream(.standardInput)
                let invocation = GuestExecInvocation(
                    sandboxID: id,
                    command: command,
                    environment: environmentOverrides,
                    workingDirectory: workdir,
                    tty: false,
                    outputMode: .multiplexed,
                    input: input,
                    closeStdinWhenInputEnds: true
                )
                let session = GuestExecSessionClient(
                    serverURL: environment.serverURL,
                    client: authenticated.client,
                    credentials: authenticated.credentials)
                remoteExitCode = try await session.run(invocation) { output in
                    switch output {
                    case .stdout(let data): FileHandle.standardOutput.write(data)
                    case .stderr(let data): FileHandle.standardError.write(data)
                    }
                }
            }
            if remoteExitCode != 0 {
                throw ExitCode(remoteExitCode)
            }
        }
    }

    struct Attach: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Open a fresh interactive shell inside a sandbox.")

        @OptionGroup var connection: ConnectionOptions

        @Argument(help: "Sandbox id.")
        var id: String

        @Option(name: .long, help: "Shell executable inside the sandbox.")
        var shell = "/bin/sh"

        @Option(name: .long, help: "Environment override in KEY=VALUE form; repeatable.")
        var env: [String] = []

        @Option(name: .long, help: "Working directory inside the sandbox.")
        var workdir: String?

        private enum RunOutcome: Sendable {
            case exited(Int32)
            case terminated(Int32)
        }

        func run() async throws {
            var remoteExitCode: Int32 = 0
            var terminationSignal: Int32?
            try await runHandlingCLIErrors {
                guard !shell.isEmpty else {
                    throw CLIError.config("Sandbox attach requires a non-empty --shell value.")
                }
                let environmentOverrides = try parseGuestExecEnvironment(env)
                let terminal = try RawTerminal()
                let initialSize = try terminal.size()
                let environment = try CLIEnvironment.resolve(connection)
                let authenticated = environment.makeAuthenticatedSession()
                // Cover the entire raw-mode interval, including entry and restoration.
                let terminationMonitor = TerminalTerminationMonitor()
                defer { withExtendedLifetime(terminationMonitor) {} }
                let outcome = try await withRawTerminal(terminal) {
                    let resizeMonitor = TerminalResizeMonitor(terminal: terminal)
                    defer { withExtendedLifetime(resizeMonitor) {} }

                    let invocation = GuestExecInvocation(
                        sandboxID: id,
                        command: [shell],
                        environment: environmentOverrides,
                        workingDirectory: workdir,
                        tty: true,
                        initialSize: initialSize,
                        outputMode: .raw,
                        input: fileHandleDataStream(.standardInput),
                        resizes: resizeMonitor.sizes
                    )
                    let session = GuestExecSessionClient(
                        serverURL: environment.serverURL,
                        client: authenticated.client,
                        credentials: authenticated.credentials)
                    return try await withThrowingTaskGroup(of: RunOutcome.self) { group in
                        group.addTask {
                            let exitCode = try await session.run(invocation) { output in
                                switch output {
                                case .stdout(let data), .stderr(let data):
                                    FileHandle.standardOutput.write(data)
                                }
                            }
                            return .exited(exitCode)
                        }
                        group.addTask {
                            for await signalNumber in terminationMonitor.signals {
                                return .terminated(signalNumber)
                            }
                            return .terminated(0)
                        }
                        guard let first = try await group.next() else {
                            throw CLIError.guestExec("Sandbox attach ended without a result.")
                        }
                        group.cancelAll()
                        return first
                    }
                }
                switch outcome {
                case .exited(let code): remoteExitCode = code
                case .terminated(let signalNumber): terminationSignal = signalNumber
                }
            }
            if let terminationSignal { reraiseTerminationSignal(terminationSignal) }
            if remoteExitCode != 0 {
                throw ExitCode(remoteExitCode)
            }
        }
    }

    struct Forward: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Reach ports inside a sandbox from this computer.",
            discussion: """
                Listens on this computer and carries each connection to the port in the \
                sandbox, until you press Control-C. Whatever listens there can be bound \
                to localhost. For example, to open a web server that listens on port 3000:

                  strato sandbox forward <id> 3000
                  open http://localhost:3000
                """)

        @OptionGroup var connection: ConnectionOptions

        @Argument(help: "Sandbox id.")
        var id: String

        @Argument(help: "Port in the sandbox, or LOCAL:PORT to listen on another local port; repeatable.")
        var ports: [String]

        @Option(name: .long, help: "Local address to listen on.")
        var address = "127.0.0.1"

        func run() async throws {
            try await runHandlingCLIErrors {
                let mappings = try ports.map(PortMapping.init)
                let environment = try CLIEnvironment.resolve(connection)
                let forwarder = SandboxPortForwarder(
                    serverURL: environment.serverURL, sandboxID: id,
                    credentials: environment.makeAuthenticatedSession().credentials)
                try await forwarder.run(mappings, address: address) { event in
                    let line =
                        switch event {
                        case .listening(let address, let port): "\(address) leads to port \(port) in the sandbox"
                        case .nothingListening(let port): "Nothing in the sandbox listens on port \(port) yet"
                        case .connectionFailed(let port, let message): "Port \(port): \(message)"
                        }
                    FileHandle.standardError.write(Data("\(line)\n".utf8))
                }
            }
        }
    }
}
