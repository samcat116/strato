import ArgumentParser
import Foundation
import Logging
import StratoAgentCore

extension StratoAgent {
    /// Gets the host's FRR ready for the agent (STR-437).
    struct SetupFRR: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "setup-frr",
            abstract: "Start FRR and give it a first config (run by the installer)",
            discussion: """
                Turns on the daemons Strato needs and starts FRR now and at every boot. With --as-number it \
                also writes a first config from [host_uplink] in the agent's config, so this host can peer \
                with its upstream routers before the agent has reached the control plane. A config that \
                Strato didn't write is left alone.
                """)

        @Option(name: .long, help: "Path to the agent's configuration file")
        var configFile: String?

        @Option(name: .long, help: "The site's AS number")
        var asNumber: UInt32?

        func run() async throws {
            let logger = Logger(label: "strato-agent.setup-frr") { label in
                StreamLogHandler.standardError(label: label)
            }
            do {
                let config =
                    if let configFile {
                        try await AgentConfig.load(from: configFile, logger: logger)
                    } else {
                        try await AgentConfig.loadDefaultConfig(logger: logger)
                    }
                if config.manageFRR == false {
                    print("Leaving FRR to you, because the agent's config has manage = false under [frr].")
                    return
                }
                let first = try asNumber.map { try FRRConfig(asNumber: $0, host: config.hostUplink) }
                try await report(FRRSetup(host: FRRHost(), logger: logger).run(first))
            } catch {
                FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
                throw ExitCode.failure
            }
        }

        private func report(_ outcome: FRRSetup.Outcome) throws {
            switch outcome {
            case .operatorConfig:
                print("FRR already has a config that Strato didn't write. Strato leaves it and FRR's daemons alone.")
                print("At a BGP site, remove /etc/frr/frr.conf and run this again to let Strato manage FRR.")
            case .ready:
                print("FRR is running.")
            case .alreadyConfigured:
                print("FRR is running with the config the agent wrote for this host's site.")
            case .configured(let sessions):
                for session in sessions {
                    print("BGP session with \(session.peer): \(session.isEstablished ? "up" : session.state)")
                }
                guard sessions.contains(where: \.isEstablished) else {
                    throw FRRError.unavailable(
                        "FRR has a config but no BGP session came up. Check the links, the AS number and the "
                            + "upstream routers: without a session this host may be unreachable after a reboot")
                }
            }
        }
    }
}
