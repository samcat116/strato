import Foundation
import StratoShared

/// Reports whether this host's FRR runs and has its BGP sessions (STR-437).
///
/// Only BGP and peered sites need FRR. At other sites it is reported as disabled,
/// and a missing or stopped FRR is only mentioned.
public struct FRRDependencyModule: NodeDependencyModule {
    /// What the agent expects of FRR at the moment.
    public struct Expectation: Sendable, Equatable {
        /// Whether this host is at a BGP or peered site.
        public let isRequired: Bool
        /// The neighbors that must have a session. Empty when the operator
        /// configures FRR, and any one session will do.
        public let peers: [String]
        /// Whether the neighbors are the site's other hosts (STR-447). One that is
        /// down, or a site with a single host, says nothing about this host.
        public let arePeersHosts: Bool
        /// Why the agent couldn't configure FRR, if it couldn't.
        public let configurationFailure: String?

        public init(
            isRequired: Bool, peers: [String] = [], arePeersHosts: Bool = false, configurationFailure: String? = nil
        ) {
            self.isRequired = isRequired
            self.peers = peers
            self.arePeersHosts = arePeersHosts
            self.configurationFailure = configurationFailure
        }
    }

    public let id = NodeDependencyID.frr
    public let role = NodeDependencyRole.routing
    public let affectedCapabilities = [NodeCapability.dynamicRouting]

    private let systemd: any SystemdControlling
    private let version: @Sendable () async -> String?
    private let runningVersion: @Sendable () async -> String?
    private let expectation: @Sendable () async -> Expectation
    private let sessions: @Sendable () async throws -> [FRRSession]
    private let vrrpGroups: @Sendable () async throws -> [VRRPGroup]

    public init(
        systemd: any SystemdControlling,
        version: @escaping @Sendable () async -> String?,
        runningVersion: @escaping @Sendable () async -> String? = { nil },
        expectation: @escaping @Sendable () async -> Expectation,
        sessions: @escaping @Sendable () async throws -> [FRRSession],
        vrrpGroups: @escaping @Sendable () async throws -> [VRRPGroup]
    ) {
        self.systemd = systemd
        self.version = version
        self.runningVersion = runningVersion
        self.expectation = expectation
        self.sessions = sessions
        self.vrrpGroups = vrrpGroups
    }

    public func inspect() async -> NodeDependencyInspection {
        async let unit = systemd.inspect(unit: FRRHost.service)
        async let installedVersion = version()
        async let daemonVersion = runningVersion()
        let (service, installed, expected, running) = await (unit, installedVersion, expectation(), daemonVersion)

        let problem = Self.serviceProblem(service, isInstalled: installed != nil)
        var health = NodeDependencyFunctionalHealth(state: .healthy, reason: problem)
        if expected.isRequired {
            if let problem {
                health = NodeDependencyFunctionalHealth(state: .unhealthy, reason: problem)
            } else {
                health = await sessionHealth(expected)
            }
        }
        // A container agent can reach the host's FRR through a mounted socket
        // but not the host's systemd.
        let isElsewhere = [.missing, .unknown].contains(service.supervisorState) && installed != nil
        return NodeDependencyInspection(
            supervisorState: isElsewhere ? .notApplicable : service.supervisorState,
            installedVersion: installed, compatibility: .compatible, functionalState: health.state,
            reason: health.reason, isNeeded: expected.isRequired
        )
        .judged(by: .frr, version: running ?? installed, isRequired: expected.isRequired)
        .reportingRunningVersion(running, software: "FRR")
    }

    private static func serviceProblem(
        _ service: SystemdUnitObservation, isInstalled: Bool
    ) -> NodeDependencyFailureReason? {
        guard isInstalled else {
            return .init(
                code: .missingBinary, message: "FRR is not installed. Run the agent's installer again to add it")
        }
        switch service.supervisorState {
        case .failed: return .init(code: .failedUnit, message: "\(FRRHost.service) is \(service.activeState)")
        case .inactive: return .init(code: .inactiveUnit, message: "\(FRRHost.service) is \(service.activeState)")
        default: return nil
        }
    }

    private func sessionHealth(_ expected: Expectation) async -> NodeDependencyFunctionalHealth {
        let current: [FRRSession]
        let groups: [VRRPGroup]
        do {
            current = try await sessions()
            // The hosts of a peered site share an address.
            groups = expected.arePeersHosts ? try await vrrpGroups() : []
        } catch {
            return .unhealthy(expected.configurationFailure ?? error.localizedDescription)
        }
        let up = Set(current.filter(\.isEstablished).map(\.peer))
        let peers = expected.peers.isEmpty ? current.map(\.peer) : expected.peers
        let down = peers.filter { !up.contains($0) }

        var problems = expected.configurationFailure.map { [$0] } ?? []
        if peers.isEmpty, !expected.arePeersHosts { problems.append("FRR has no BGP neighbors") }
        if !down.isEmpty { problems.append("No BGP session with \(down.joined(separator: ", "))") }
        let stopped = groups.filter { !$0.isRunning }
        if !stopped.isEmpty {
            let families = stopped.map { $0.isIPv6 ? "IPv6" : "IPv4" }.joined(separator: " and ")
            problems.append(
                "This host can't take the site's shared \(families) address, because VRRP doesn't start in FRR. Check "
                    + "that the network card is up and that AppArmor allows vrrpd to use net_raw")
        }
        guard !problems.isEmpty else { return .healthy }
        // With one session left the host is still reachable. At a peered site it
        // is without any, as long as it can take the shared address.
        let canBeReached = expected.arePeersHosts && expected.configurationFailure == nil && stopped.isEmpty
        let isCutOff = down.count == peers.count && !canBeReached
        return NodeDependencyFunctionalHealth(
            state: isCutOff ? .unhealthy : .degraded,
            reason: .init(code: .functionalProbeFailed, message: problems.joined(separator: ". ")))
    }
}
