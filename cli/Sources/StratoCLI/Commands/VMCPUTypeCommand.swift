import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension VMCommand {
    struct CPUTypes: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "cpu-types",
            abstract: "List the CPU types a virtual machine can have.",
            discussion: """
                A portable level (x86-64-v2, x86-64-v3, x86-64-v4) has the same features on every host that offers \
                it, so the VM can move live between different CPUs of one vendor. 'host' passes the host's own CPU \
                through, and the VM only moves live to an identical one.
                """)

        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "Project id (defaults to the context's project).")
        var project: String?

        func run() async throws {
            try await runHandlingCLIErrors {
                let env = try CLIEnvironment.resolve(global)
                let types = try await env.makeClient()
                    .listVMCPUTypes(query: .init(projectId: try resolveProject(project, environment: env)))
                    .ok.body.json
                try printResult(types, format: global.output) {
                    var table = TextTable(headers: ["cpu type", "default"])
                    for type in types.types {
                        table.addRow([type, type == types._default ? "yes" : ""])
                    }
                    return table
                }
            }
        }
    }

    struct SetCPUType: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "set-cpu-type",
            abstract: "Change the CPU type of a stopped virtual machine.")

        @OptionGroup var global: GlobalOptions
        @Argument(help: "VM id.") var id: String
        @Argument(help: "CPU type, from `strato vm cpu-types`.") var cpuType: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let vm = try await CLIEnvironment.resolve(global).makeClient()
                    .updateVM(path: .init(vmID: id), body: .json(.init(cpuType: cpuType))).ok.body.json
                switch global.output {
                case .json:
                    print(try renderJSON(vm))
                case .table:
                    print("VM \(id) has CPU type \(cpuType) from its next start.")
                }
            }
        }
    }
}
