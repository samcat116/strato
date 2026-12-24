import Foundation
import Logging

/// The parts of the host's FRR that only its installation needs.
public protocol FRRInstallation: FRRHosting {
    /// The text of `/etc/frr/daemons`, which says what FRR starts.
    func enabledDaemons() async throws -> String
    func saveEnabledDaemons(_ text: String) async throws
    /// Starts FRR now and at every boot.
    func startService(restart: Bool) async throws
    func sessions() async throws -> [FRRSession]
}

/// Prepares the host's FRR for the agent (STR-437). The installer runs this
/// through `strato-agent setup-frr`.
///
/// A host that has only routed links can't reach the control plane before FRR
/// peers with the upstream routers, so FRR needs a config that the control plane
/// had no part in. The agent replaces it at its first sync.
public struct FRRSetup: Sendable {
    public enum Outcome: Sendable, Equatable {
        /// FRR has a config that Strato didn't write.
        case operatorConfig
        /// FRR runs, and waits for the site's settings.
        case ready
        /// The agent already configured FRR for its site, which is newer than
        /// anything the installer knows.
        case alreadyConfigured
        case configured([FRRSession])
    }

    private let host: any FRRInstallation
    private let logger: Logger
    private let pollInterval: Duration
    private static let polls = 30
    /// Everything a site type may need, because turning on another daemon later
    /// takes a restart that drops every session.
    private static let enabledDaemons = ["bgpd", "bfdd", "vrrpd"]

    public init(host: any FRRInstallation, logger: Logger, pollInterval: Duration = .seconds(1)) {
        self.host = host
        self.logger = logger
        self.pollInterval = pollInterval
    }

    /// - Parameter config: The first config, or nil to only get FRR running.
    public func run(_ config: FRRConfig?) async throws -> Outcome {
        if let reason = await host.missingTool() { throw FRRError.unavailable(reason) }
        let saved = try await host.savedConfig()
        if let saved, !FRRConfigFile.isManaged(saved), !FRRConfigFile.isUntouched(saved) { return .operatorConfig }

        let daemons = try await host.enabledDaemons()
        let wanted = FRRDaemons.enabling(Self.enabledDaemons, in: daemons)
        if wanted != daemons { try await host.saveEnabledDaemons(wanted) }
        try await host.startService(restart: wanted != daemons)

        guard let config else { return .ready }
        if let saved, FRRConfigFile.isManaged(saved), !FRRConfigFile.lacksPools(saved) { return .alreadyConfigured }

        try await poll { FRRConfigurator.requiredDaemons.isSubset(of: try await host.runningDaemons()) }
        let configurator = FRRConfigurator(host: host, logger: logger)
        await configurator.reconcile(config)
        if case .failed(let reason) = await configurator.status { throw FRRError.unavailable(reason) }

        let peers = Set(config.links.map(\.peer))
        try await poll {
            let established = try await host.sessions().filter(\.isEstablished).map(\.peer)
            return peers.isSubset(of: established)
        }
        let sessions = try await host.sessions()
        return .configured(
            config.links.map { link in
                sessions.first { $0.peer == link.peer } ?? FRRSession(peer: link.peer, state: "Idle")
            })
    }

    /// Waits a while for `condition`. The caller finds out what is missing.
    private func poll(until condition: () async throws -> Bool) async throws {
        for _ in 0..<Self.polls {
            if try await condition() { return }
            try await Task.sleep(for: pollInterval)
        }
    }
}

/// Edits FRR's `/etc/frr/daemons`, which has one `name=yes` or `name=no` line
/// per daemon.
enum FRRDaemons {
    static func enabling(_ names: [String], in text: String) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for name in names {
            // It is a shell file, so the last line for a daemon counts.
            if let index = lines.lastIndex(where: { $0.hasPrefix("\(name)=") }) {
                if !lines[index].hasPrefix("\(name)=yes") { lines[index] = "\(name)=yes" }
            } else {
                lines.insert("\(name)=yes", at: lines.last == "" ? lines.count - 1 : lines.count)
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// One BGP neighbor, as FRR reports it.
public struct FRRSession: Sendable, Equatable {
    /// The link's interface, or the neighbor's address when the link has one.
    public let peer: String
    /// FRR's name for the state: `Established` when it is up.
    public let state: String

    public var isEstablished: Bool { state == "Established" }

    public init(peer: String, state: String) {
        self.peer = peer
        self.state = state
    }

    /// Reads `show bgp vrf all summary json`, which lists a neighbor once per
    /// address family it carries.
    static func parse(_ json: Data) throws -> [FRRSession] {
        struct Peer: Decodable { let state: String }
        struct Family: Decodable { let peers: [String: Peer]? }
        let vrfs = try JSONDecoder().decode([String: [String: Family]].self, from: json)
        var states: [String: String] = [:]
        for family in vrfs.values.flatMap(\.values) {
            for (name, peer) in family.peers ?? [:] { states[name] = peer.state }
        }
        return states.map { FRRSession(peer: $0.key, state: $0.value) }.sorted { $0.peer < $1.peer }
    }
}
