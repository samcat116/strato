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
                try await AgentUpdateGuard(directory: directory, logger: logger) { controlPlane in
                    await UpdateGuardProbe(access: controlPlane, logger: logger).ask()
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
    let access: AgentControlPlaneAccess
    let logger: Logger

    func ask() async -> AgentUpdateGuard.ControlPlane {
        guard let spiffe = access.spiffe, spiffe.enabled,
            let url = URL(string: access.httpBase + AgentUpdateBridgeResponse.path)
        else { return .noIdentity }
        let svid: X509SVID
        do {
            // This runs every few seconds, and the outcome says enough.
            var quiet = logger
            quiet.logLevel = .error
            let client = try Agent.makeSPIFFEClient(config: spiffe, agentName: access.agentName, logger: quiet)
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
                url: url, svid: svid, expectedSPIFFEID: spiffe.resolvedControlPlaneSPIFFEID,
                on: MultiThreadedEventLoopGroup.singleton, logger: logger)
            return .answers
        } catch {
            logger.info("The control plane doesn't answer the update guard: \(error)")
            return .silent
        }
    }
}
