import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct ResourceClassCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "resource-class", abstract: "Inspect and configure site workload resource classes.",
        subcommands: [List.self, Configure.self], defaultSubcommand: List.self)

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the site's guaranteed and burstable policies.")
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "Site UUID.") var site: String
        func run() async throws {
            try await runHandlingCLIErrors {
                let env = try CLIEnvironment.resolve(global)
                let result = try await env.makeClient().getSite(path: .init(siteId: site)).ok.body.json
                // Flattened snapshot JSON is also the exact transport contract.
                try printResourceClasses(of: result, format: global.output)
            }
        }
    }

    struct Configure: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract:
                "Change the site's burstable policy. Omitted settings keep their current values. The allowed ranges are not recommendations for safe overcommit. Changes apply to new placement and growth only."
        )
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "Site UUID.") var site: String
        @Option(name: .long, help: "CPU allocation ratio, 1 through 64.") var cpuRatio: Double?
        @Option(name: .long, help: "Memory allocation ratio, 1 through 16.") var memoryRatio: Double?
        @Option(name: .long, help: "Fair-share CPU weight, 1 through 10000.") var cpuWeight: Int?
        @Option(
            name: .long,
            help:
                "Slow a workload down above this percentage of its memory, 1 through 99. Lower it only when the memory ratio is above 1."
        )
        var memoryHighPercent: Int?
        @Option(name: .long) var maxCpuPressure10: Double?
        @Option(name: .long) var maxMemoryPressure10: Double?
        @Option(name: .long) var maxTelemetryAgeSeconds: Int?
        func run() async throws {
            try await runHandlingCLIErrors {
                let env = try CLIEnvironment.resolve(global)
                let client = env.makeClient()
                let existing = try await client.getSite(path: .init(siteId: site)).ok.body.json
                guard let current = existing.resourceClasses?.first(where: { $0.value1.kind == .burstable }) else {
                    throw CLIError.unexpectedResponse("The site has no burstable policy to edit.")
                }
                var policy = current.value1
                if let cpuRatio { policy.cpuAllocationRatio = cpuRatio }
                if let memoryRatio { policy.memoryAllocationRatio = memoryRatio }
                if let cpuWeight { policy.cpuWeight = cpuWeight }
                if let memoryHighPercent { policy.memoryHighPercent = memoryHighPercent }
                if let maxCpuPressure10 { policy.maxCPUPressure10 = maxCpuPressure10 }
                if let maxMemoryPressure10 { policy.maxMemoryPressure10 = maxMemoryPressure10 }
                if let maxTelemetryAgeSeconds { policy.maxTelemetryAgeSeconds = maxTelemetryAgeSeconds }
                guard policy != current.value1 else {
                    try printResourceClasses(of: existing, format: global.output)
                    return
                }
                let result = try await client.updateSiteBurstablePolicy(
                    path: .init(siteId: site),
                    body: .json(.init(expectedRevision: current.value2.revision, policy: policy))
                ).ok.body.json
                try printResourceClasses(of: result, format: global.output)
            }
        }
    }
}

private func printResourceClasses(of site: Components.Schemas.SiteDetail, format: OutputFormat) throws {
    let classes = site.resourceClasses ?? []
    let burstable = burstableAvailability(site.burstableBackends?.map(\.rawValue) ?? [])
    try printResult(classes, format: format) {
        var table = TextTable(headers: [
            "class", "id", "revision", "CPU ratio", "memory ratio", "weight", "memory high", "available for",
        ])
        for snapshot in classes {
            let policy = snapshot.value1
            table.addRow([
                policy.kind.rawValue, snapshot.value2.classID, String(snapshot.value2.revision),
                String(policy.cpuAllocationRatio), String(policy.memoryAllocationRatio), String(policy.cpuWeight),
                String(policy.memoryHighPercent), policy.kind == .guaranteed ? "everything (default)" : burstable,
            ])
        }
        return table
    }
}
