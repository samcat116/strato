import ArgumentParser
import Foundation
import Logging
import NIOPosix
import StratoAgentCore
import StratoAgentSPIFFE
import StratoShared

extension StratoAgent {
    /// Started by the previous agent as a service of its own, from the binary
    /// that the update kept.
    struct UpdateGuard: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "update-guard",
            abstract: "Go back to this version if the one that replaces it doesn't work",
            shouldDisplay: false)

        @Option(name: .long, help: "Directory with the record of the update")
        var directory: String

        func run() async throws {
            let factory = AgentLogHandlerFactory(logLevel: .info, metadataProvider: nil)
            let logger = Logger(label: "strato-agent.update-guard") { factory.makeHandler(label: $0) }
            do {
                try await AgentUpdateGuard(directory: directory, logger: logger) { options in
                    await UpdateGuardProbe(options: options, logger: logger).ask()
                }.run()
            } catch {
                // systemd starts the guard again, and it carries on from its record.
                logger.error("The update guard failed: \(error)")
                exitImmediately(1)
            }
            exitImmediately(0)
        }
    }
}

/// Asks the control plane for something small, with the identity that the agent
/// uses, to tell an agent that can't connect from a control plane that is away.
private struct UpdateGuardProbe {
    let options: [String]
    let logger: Logger

    func ask() async -> AgentUpdateGuard.ControlPlane {
        let target: (url: URL, identity: String)
        let svid: X509SVID
        // The agent has said what there is to say about its config, and this runs
        // every few seconds.
        var quiet = logger
        quiet.logLevel = .error
        do {
            let options = try AgentOptions.parse(self.options)
            let config =
                if let configFile = options.configFile {
                    try await AgentConfig.load(from: configFile, logger: quiet)
                } else {
                    try await AgentConfig.loadDefaultConfig(logger: quiet)
                }
            let base = WebSocketURLs.httpBase(of: options.controlPlaneURL ?? config.controlPlaneURL)
            guard let spiffe = config.spiffe, spiffe.enabled,
                let url = URL(string: base + AgentUpdateBridgeResponse.path)
            else { return .noIdentity }
            target = (url, spiffe.resolvedControlPlaneSPIFFEID)
            let client = try Agent.makeSPIFFEClient(
                config: spiffe, agentName: options.agentID ?? ProcessInfo.processInfo.hostName, logger: quiet)
            defer { Task { await client.close() } }
            svid = try await StageBudget.run(seconds: 15, stage: "update-guard-identity", onTimeout: .abandon) {
                try await client.fetchX509SVID()
            }
        } catch {
            logger.warning("The update guard has no identity to ask the control plane with: \(error)")
            return .noIdentity
        }
        do {
            _ = try await SPIFFEUpdateBridge.fetch(
                url: target.url, svid: svid, expectedSPIFFEID: target.identity,
                on: MultiThreadedEventLoopGroup.singleton, logger: logger)
            return .answers
        } catch {
            logger.info("The control plane doesn't answer the update guard: \(error)")
            return .silent
        }
    }
}
