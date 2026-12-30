import ArgumentParser
import Foundation
import Logging
import StratoAgentCore

extension HostRequirementCheck {
    /// The programs in the catalog whose version this can read. A minimum for
    /// anything else would never be checked.
    enum ReadableProgram: String {
        case libvirt, ovs, frr, firecracker
        case ovnHost = "ovn-host"
    }

    /// The version that runs, or the installed one when the running one can't be read.
    @Sendable static func version(of id: String, firecrackerBinaryPath: String) async -> String? {
        switch ReadableProgram(rawValue: id) {
        case .libvirt:
            guard case .reachable(let version) = await LibvirtProbe.probe() else { return nil }
            return version.description
        case .ovs:
            if let running = await DependencyDaemonVersionProbe.appctlVersion(.ovs) { return running }
            return await DependencyVersionProbe.version(candidates: DependencyVersionProbe.ovsCandidates)
        case .ovnHost:
            if let running = await DependencyDaemonVersionProbe.appctlVersion(.ovn) { return running }
            return await DependencyVersionProbe.version(candidates: DependencyVersionProbe.ovnCandidates)
        case .frr:
            if let running = await FRRHost().runningVersion() { return running }
            return await DependencyVersionProbe.version(candidates: DependencyVersionProbe.frrCandidates)
        case .firecracker:
            return await HypervisorProbe.firecrackerVersion(binaryPath: firecrackerBinaryPath)
        case nil:
            return nil
        }
    }

    /// What this build misses on this host, for an agent with these options.
    static func report(for options: AgentOptions) async -> HostRequirementReport {
        // A simulated agent uses nothing of the host.
        guard !options.simulate else { return HostRequirementReport(problems: []) }
        let logger = Logger(label: "strato-agent.check-host") { StreamLogHandler.standardError(label: $0) }
        let config: AgentConfig
        do {
            config =
                if let configFile = options.configFile {
                    try await AgentConfig.load(from: configFile, logger: logger)
                } else {
                    try await AgentConfig.loadDefaultConfig(logger: logger)
                }
        } catch {
            return HostRequirementReport(problems: [
                .init(
                    id: "config",
                    message: "the agent's config doesn't work with this version (\(error.localizedDescription))")
            ])
        }
        if config.simulation?.enabled == true { return HostRequirementReport(problems: []) }
        let firecracker =
            options.firecrackerBinaryPath ?? config.firecrackerBinaryPath ?? AgentConfig.defaultFirecrackerBinaryPath
        let setup = Setup(
            config: config, firecrackerBinaryPath: firecracker,
            frrConfig: try? String(contentsOfFile: "/etc/frr/frr.conf", encoding: .utf8))
        return await HostRequirementCheck(setup: setup) {
            await version(of: $0, firecrackerBinaryPath: firecracker)
        }.run()
    }
}

extension AgentUpdateHostCheck {
    /// Has the next agent check this host for the options this process runs with.
    static func forThisProcess(arguments: [String] = CommandLine.arguments) -> AgentUpdateHostCheck {
        var options = Array(arguments.dropFirst())
        if options.first == StratoAgent.Run.configuration.commandName { options.removeFirst() }
        return AgentUpdateHostCheck(options: options) { [options] in
            guard let parsed = try? AgentOptions.parse(options) else { return HostRequirementReport(problems: []) }
            return await HostRequirementCheck.report(for: parsed)
        }
    }
}

extension StratoAgent {
    /// Lets the running agent ask the next one, before it is replaced, whether
    /// this host has what it needs. Changes nothing.
    struct CheckHost: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "check-host",
            abstract: "Print what this version of the agent needs and this host lacks, as JSON",
            discussion: """
                Takes the options of `run`. Exits with 0 when it could check the host, whether or not \
                something is missing. An empty list of problems means that the host is ready.
                """)

        @OptionGroup var options: AgentOptions

        func run() async throws {
            print(try HostRequirementCommandOutput.json(await HostRequirementCheck.report(for: options)))
        }
    }

    struct UpdateContract: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "update-contract",
            abstract: "Print what this version can do for the agent that it replaces, as JSON",
            shouldDisplay: false)

        func run() throws {
            print(try HostRequirementCommandOutput.json(AgentUpdateContract.current))
        }
    }
}

private enum HostRequirementCommandOutput {
    static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
