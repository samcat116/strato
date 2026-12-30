import ArgumentParser
import Foundation
import Logging
import StratoAgentCore

extension StratoAgent {
    /// Started by an agent that stops, and outlives it.
    struct ResolverExpiry: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "resolver-expiry",
            abstract: "Stop the host resolver if no agent takes it over (started by the agent)",
            shouldDisplay: false)

        @Option(name: .long, help: "Directory of the resolver")
        var directory: String

        @Option(name: .long, help: "The handover that this process was started for")
        var token: String

        func run() async throws {
            // The agent ignores this signal, and a child inherits that.
            signal(SIGTERM, SIG_DFL)
            guard let token = UUID(uuidString: token) else { throw ValidationError("--token must be a UUID") }
            guard let handover = ResolverHandover.load(root: directory) else { return }
            let factory = AgentLogHandlerFactory(logLevel: .info, metadataProvider: nil)
            let logger = Logger(label: "strato-agent.resolver-expiry") { factory.makeHandler(label: $0) }
            await StratoAgentCore.ResolverExpiry(
                root: directory, token: token,
                host: ResolverProcessHost(binaryPath: handover.program.path, logger: logger), logger: logger
            ).run()
        }
    }
}
