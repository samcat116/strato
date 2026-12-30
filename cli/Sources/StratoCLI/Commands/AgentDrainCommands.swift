import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension AgentCommand {
    struct Cordon: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "cordon", abstract: "Stop placing new work on a host. What runs there goes on.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Agent id.") var agent: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.cordonAgent(path: .init(agentId: agent)).noContent
            return ["status": "completed", "agentId": agent]
        }
    }

    struct Uncordon: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "uncordon", abstract: "Put a host back to work after cordon or drain.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Agent id.") var agent: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.uncordonAgent(path: .init(agentId: agent)).noContent
            return ["status": "completed", "agentId": agent]
        }
    }

    struct Drain: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "drain", abstract: "Move the running VMs off a host before work that interrupts them.",
            discussion: """
                Shows first what will move and what has to stay, and asks. Then the host gets no new work, and its VMs \
                move while they run. Nothing is ever stopped. Follow it with 'strato agent drain-status', and put the \
                host back to work with 'strato agent uncordon'.
                """)
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Agent id.") var agent: String
        @Flag(name: .long, help: "Start without asking.") var yes = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let client = try CLIEnvironment.resolve(global).makeClient()
                if !yes {
                    let plan = try await client.getAgentDrain(path: .init(agentId: agent)).ok.body.json
                    try printDrain(plan, format: global.output)
                    guard standardInputIsTerminal() else {
                        throw CLIError.config("Pass --yes to start without being asked. Nothing was changed.")
                    }
                    FileHandle.standardError.write(Data("\nEmpty this host? Type yes: ".utf8))
                    guard readLine() == "yes" else { throw CLIError.config("Nothing was changed.") }
                }
                let started = try await client.drainAgent(path: .init(agentId: agent)).accepted.body.json
                try printDrain(started, format: global.output)
            }
        }
    }

    struct DrainStatus: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "drain-status",
            abstract: "Show how far emptying a host has got, or what it would do.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Agent id.") var agent: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let client = try CLIEnvironment.resolve(global).makeClient()
                try printDrain(
                    await client.getAgentDrain(path: .init(agentId: agent)).ok.body.json, format: global.output)
            }
        }
    }

    struct StopDrain: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "stop-drain",
            abstract: "Start no more moves off a host. Those under way finish, and it still gets no new work.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Agent id.") var agent: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let client = try CLIEnvironment.resolve(global).makeClient()
                try printDrain(
                    await client.stopAgentDrain(path: .init(agentId: agent)).ok.body.json, format: global.output)
            }
        }
    }
}

private func printDrain(_ drain: Components.Schemas.AgentDrain, format: OutputFormat) throws {
    if format == .table {
        // Beside the table, so that scripts still read only workloads.
        let state = drain.status?.value1.rawValue ?? "not started"
        let newWork = drain.cordoned ? "takes no new work" : "takes new work"
        FileHandle.standardError.write(Data("Drain: \(state). The host \(newWork).\n".utf8))
    }
    try printResult(drain, format: format) {
        var table = TextTable(headers: ["outcome", "kind", "name", "id", "reason"])
        for workload in drain.workloads {
            table.addRow([
                workload.outcome.rawValue, workload.kind == .sandbox ? "sandbox" : "vm", workload.name ?? "",
                workload.id, workload.reason ?? "",
            ])
        }
        return table
    }
}
