import ArgumentParser
import Foundation
import StratoAgentCore

#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension StratoAgent {
    /// Moves the host's only network card onto the uplink bridge (STR-440). Only
    /// an operator runs this. The agent never does.
    struct HostUplink: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "host-uplink",
            abstract: "Share this host's only network card between the host and its VMs",
            discussion: """
                At a LAN site, the card has to be on the uplink bridge, and the host's own \
                addresses have to move there with it. The move checks the gateway and the \
                control plane, asks you to confirm that you can still reach the host, and \
                otherwise undoes itself, also after a restart.
                """,
            subcommands: [Move.self, Confirm.self, Status.self, Undo.self, RunMove.self, Recover.self])
    }
}

extension StratoAgent.HostUplink {
    struct Move: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Move the card and the host's addresses onto the uplink bridge")

        @Option(name: .long, help: "The network card (default: the one with the default route)")
        var interface: String?

        @Option(name: .long, help: "The uplink bridge (default: the one in the agent's config, or br-ex)")
        var bridge: String?

        @Option(name: .long, help: "Path to the agent's configuration file")
        var configFile: String?

        @Option(name: .long, help: "Seconds until the gateway and the control plane must answer")
        var checkTimeout = 60

        @Option(name: .long, help: "Seconds you have to confirm the move")
        var confirmTimeout = 120

        @Flag(name: .long, help: "Keep the move when the checks pass, without asking")
        var noConfirm = false

        @Flag(name: .long, help: "Don't check the connection to the control plane")
        var skipControlPlaneCheck = false

        @Flag(name: .long, help: "Show what would change, and stop")
        var dryRun = false

        @Flag(name: .shortAndLong, help: "Start without asking")
        var yes = false

        func validate() throws {
            guard (10...3600).contains(checkTimeout), (10...3600).contains(confirmTimeout) else {
                throw ValidationError("The timeouts must be between 10 and 3600 seconds.")
            }
            for name in [interface, bridge].compactMap({ $0 }) where !NetworkInterfaceName.isValid(name) {
                throw ValidationError("'\(name)' is not a network interface name.")
            }
        }

        func run() async throws {
            try requireRoot()
            let mover = HostUplinkMover()
            if let old = try mover.store.load(), old.phase != .undone {
                throw HostUplinkMoveError(
                    old.phase == .confirmed
                        ? "\(old.card) was already moved to \(old.bridge). Run host-uplink undo to move it back."
                        : "A move is already running, or ended halfway. See host-uplink status.")
            }
            let config =
                if let configFile { try await AgentConfig.load(from: configFile) } else {
                    try await AgentConfig.loadDefaultConfig(searchPaths: [AgentConfig.defaultConfigPath])
                }
            let card = if let interface { interface } else { try await mover.defaultCard() }
            let bridge =
                bridge ?? config.hostUplink?.bridge ?? config.ovnUplink?.bridge ?? OVNUplinkConfig.defaultBridge
            let controlPlane = try skipControlPlaneCheck ? nil : Self.endpoint(of: config.controlPlaneURL)

            let observation = try await mover.observe(card: card, bridge: bridge)
            let plan = try HostUplinkMovePlan(observation, bridge: bridge)
            // A connection that doesn't work now can't tell whether the move broke it.
            if let controlPlane { try await mover.connect(host: controlPlane.host, port: controlPlane.port) }

            say("This moves \(card) and the host's addresses to the bridge \(bridge):")
            for address in plan.addressing.addresses.sorted() { say("  address  \(address)") }
            for route in plan.addressing.routes.map(\.description).sorted() { say("  route    \(route)") }
            for server in plan.addressing.dnsServers.sorted() { say("  DNS      \(server)") }
            for warning in await mover.warnings(about: card) {
                say("Warning: \(warning). The host's traffic will use \(bridge) instead, so they may need a change.")
            }
            if dryRun {
                for file in plan.files { say("\n--- \(file.path)\n\(file.contents)", terminator: "") }
                return
            }
            say("The host is off the network for a few seconds. Open connections normally survive that.")
            if !noConfirm {
                say("Afterward you have \(confirmTimeout) seconds to confirm. If you don't, the move is undone.")
            }
            if !yes, !(await ask("Type yes to start: ", until: { false })) { throw ExitCode.failure }

            let record = HostUplinkMoveRecord(
                id: UUID().uuidString, plan: plan,
                sourceFiles: [observation.card.networkFile].compactMap { $0 } + observation.card.dropIns,
                controlPlane: controlPlane, needsConfirmation: !noConfirm, checkSeconds: checkTimeout,
                confirmSeconds: confirmTimeout, bootID: try HostUplinkMover.bootID())
            try await mover.start(record, plan: plan)
            try await follow(mover.store)
        }

        static func endpoint(of url: String) throws -> (host: String, port: Int) {
            guard let parts = URLComponents(string: url), let host = parts.host, !host.isEmpty else {
                throw HostUplinkMoveError("The control plane URL \(url) in the agent's config has no host.")
            }
            let isTLS = parts.scheme == "wss" || parts.scheme == "https"
            return (host.trimmingCharacters(in: ["[", "]"]), parts.port ?? (isTLS ? 443 : 80))
        }
    }

    struct Confirm: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Keep a move, from a new connection to the host")

        func run() async throws {
            try requireRoot()
            let store = HostUplinkMoveStore.standard
            guard let record = try store.load(), record.isUnresolved else {
                throw HostUplinkMoveError("No move is waiting for a confirmation.")
            }
            guard record.phase == .awaitingConfirmation else {
                throw HostUplinkMoveError("The move is not ready to be confirmed (\(record.phase.rawValue)).")
            }
            try store.confirm(record)
            try await follow(store)
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show whether the card was moved")

        func run() async throws {
            guard let record = try HostUplinkMoveStore.standard.load() else {
                say("This host's card was not moved.")
                return
            }
            say("\(record.card) to \(record.bridge): \(record.phase.rawValue)")
            if let problem = record.problem { say(problem) }
            guard record.phase == .confirmed else { return }
            let sources = record.sourceFiles.map { try? String(contentsOfFile: $0, encoding: .utf8) }
            if sources.contains(nil) || HostUplinkMovePlan.digest(of: sources.compactMap { $0 }) != record.sourceDigest
            {
                say(
                    "The configuration of \(record.card) changed since the move. The bridge still has the old one. To "
                        + "apply the new one, run host-uplink undo and then host-uplink move.")
            }
        }
    }

    struct Undo: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Move the card and the host's addresses back")

        @Flag(name: .shortAndLong, help: "Start without asking")
        var yes = false

        func run() async throws {
            try requireRoot()
            let mover = HostUplinkMover()
            say("This gives the card its addresses back. VMs on this host lose their outside connection.")
            if !yes, !(await ask("Type yes to start: ", until: { false })) { throw ExitCode.failure }
            try await mover.startUndo()
            try await follow(mover.store, isUndo: true)
        }
    }

    /// The move itself, in the unit that `Move` starts.
    struct RunMove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "run-move", shouldDisplay: false)
        func run() async throws { try await HostUplinkMover().runMove() }
    }

    /// From the unit that undoes an unfinished move.
    struct Recover: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "recover", shouldDisplay: false)
        func run() async throws { try await HostUplinkMover().recover() }
    }
}

private func requireRoot() throws {
    #if os(Linux)
    guard geteuid() == 0 else { throw HostUplinkMoveError("Run this as root.") }
    #else
    throw HostUplinkMoveError("Only Linux hosts have an uplink bridge.")
    #endif
}

/// Reports a move until it ends, and asks for the confirmation. The move does not
/// depend on this process.
private func follow(_ store: HostUplinkMoveStore, isUndo: Bool = false) async throws {
    var last: HostUplinkMoveRecord.Phase?
    while true {
        guard let record = try store.load() else { return }
        let isNew = record.phase != last
        last = record.phase
        switch record.phase {
        case .prepared:
            break
        case .moving:
            if isNew { say("Moving \(record.card) to \(record.bridge) and checking the connection.") }
        case .awaitingConfirmation:
            guard isNew, !store.isConfirmed(record) else { break }
            say("The host works on \(record.bridge), and the gateway and the control plane answer.")
            guard isatty(STDIN_FILENO) == 1 else {
                say("Run strato-agent host-uplink confirm within \(record.confirmSeconds) seconds to keep it.")
                break
            }
            let isConfirmed = await ask(
                "Type yes to keep it: ", until: { (try? store.load())?.phase != .awaitingConfirmation })
            if isConfirmed { try store.confirm(record) }
        case .undoing:
            if isNew { say(["Undoing the move.", record.problem].compactMap { $0 }.joined(separator: " ")) }
        case .confirmed:
            say("Done. \(record.card) is on \(record.bridge), and stays there after a restart.")
            return
        case .undone:
            say("The card is as it was before.")
            if isUndo { return }
            throw ExitCode.failure
        case .undoFailed:
            say(record.problem ?? "The move could not be undone completely.")
            throw ExitCode.failure
        }
        try await Task.sleep(for: .milliseconds(300))
    }
}

/// Whether the operator typed yes. Gives up when `until` says that the answer
/// doesn't matter anymore.
private func ask(_ question: String, until isOver: () -> Bool) async -> Bool {
    say(question, terminator: "")
    while !isOver() {
        var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        guard poll(&input, 1, 0) > 0 else {
            try? await Task.sleep(for: .milliseconds(200))
            continue
        }
        guard let answer = readLine() else { return false }
        if answer.trimmingCharacters(in: .whitespaces).lowercased() == "yes" { return true }
        say("Not confirmed. \(question)", terminator: "")
    }
    say("")
    return false
}

/// Shows at once, even through a pipe.
private func say(_ text: String, terminator: String = "\n") {
    print(text, terminator: terminator)
    fflush(nil)
}
