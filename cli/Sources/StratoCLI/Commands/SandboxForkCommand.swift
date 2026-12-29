import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension SandboxCommand {
    struct Fork: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Start new sandboxes from a snapshot.",
            discussion: """
                Each fork continues from the snapshot's memory and disk, with its own identity and \
                addresses. Either all of them are accepted or none are. After that they start \
                separately, and the command fails if any of them does.

                --env is laid over the source sandbox's variables. Only commands started in the fork \
                with 'sandbox exec' or 'sandbox attach' see it. A process that was running when the \
                snapshot was taken keeps the environment it had.

                Forks take over the source's network and security groups, but not its resource class. \
                In another project they get that project's default group.
                """)

        @OptionGroup var global: GlobalOptions
        @OptionGroup var metadataOptions: NewMetadataOptions

        @Argument(help: "Id of the sandbox that was snapshotted.")
        var sandboxID: String

        @Argument(help: "Snapshot id.")
        var snapshotID: String

        @Option(name: .shortAndLong, help: "How many forks to make, up to 32.")
        var count = 1

        @Option(name: .long, help: "Name of the fork. Several are numbered, as in NAME-1.")
        var name: String?

        @Option(name: .long, help: "Environment variable in KEY=VALUE form; repeatable.")
        var env: [String] = []

        @Option(name: .long, help: "Idle budget of each fork in seconds (auto-delete).")
        var ttl: Int?

        @Option(name: .long, help: "Project id (defaults to the source sandbox's project).")
        var project: String?

        @Option(name: .long, help: "Environment name (defaults to the source sandbox's).")
        var environment: String?

        @Option(name: .long, help: "Network name. Needed for a networked sandbox that is forked into another project.")
        var network: String?

        @Option(name: .long, help: "Security group id; repeatable. Replaces the groups the forks would get.")
        var securityGroup: [String] = []

        @Option(
            name: .long, help: "Resource class site UUID; use with --resource-class-id. Omit both for guaranteed.")
        var resourceClassSite: String?

        @Option(name: .long, help: "Class UUID, from `strato resource-class list`.")
        var resourceClassId: String?

        @Flag(name: .long, help: "Return immediately instead of waiting for the forks to start.")
        var noWait = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let client = try CLIEnvironment.resolve(global).makeClient()
                var forks = try await forkSandboxSnapshot(
                    client, sandboxID: sandboxID, snapshotID: snapshotID,
                    request: .init(
                        count: count, labels: try metadataOptions.labels, annotations: try metadataOptions.annotations,
                        name: name,
                        env: try parseGuestExecEnvironment(env).map { .init(additionalProperties: $0) },
                        ttlSeconds: ttl, projectId: project, environment: environment,
                        resourceClass: try parseResourceClassReference(
                            site: resourceClassSite, classID: resourceClassId),
                        networkName: network, securityGroupIds: securityGroup.isEmpty ? nil : securityGroup))
                if !noWait { forks = try await waitForForks(forks, client: client) }

                try printResult(forks, format: global.output) {
                    var table = TextTable(headers: ["id", "name", "status", "operation"])
                    for fork in forks { table.addRow([fork.id, fork.name, fork.status.rawValue, fork.operationId]) }
                    return table
                }
                guard !noWait else { return }
                let unsuccessful = forks.filter { $0.status != .succeeded }
                for fork in unsuccessful {
                    FileHandle.standardError.write(
                        Data("Error: \(fork.name): \(fork.error ?? "did not start")\n".utf8))
                }
                if !unsuccessful.isEmpty { throw ExitCode.failure }
            }
        }
    }
}
