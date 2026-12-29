import Foundation
import StratoShared

// Programs that the installer puts on a host only for Strato.

/// CoreDNS, which the agent runs as the DNS resolver of the networks on this host.
///
/// It affects no capability. The agent reports separately whether the host can
/// run a resolver, and without one the control plane gives no network in the site
/// a resolver.
public struct CoreDNSDependencyModule: NodeDependencyModule {
    public enum Status: Sendable, Equatable {
        /// The configuration turns the resolver off.
        case notNeeded
        case missing
        /// CoreDNS is installed, but the agent found something else missing when
        /// it started, or found no CoreDNS then.
        case unusable
        /// No network on this host needs a resolver at the moment.
        case idle
        case serving
        case failing(count: Int)
        /// The agent can't write CoreDNS's configuration.
        case unconfigured(reason: String)
    }

    public let id = NodeDependencyID.coredns
    public let role = NodeDependencyRole.networking
    public let ownership = NodeDependencyOwnership.reconcile
    public let affectedCapabilities: [NodeCapability] = []

    private let version: @Sendable () async -> String?
    private let runningVersion: @Sendable () async -> String?
    private let status: @Sendable () async -> Status

    public init(
        version: @escaping @Sendable () async -> String?,
        runningVersion: @escaping @Sendable () async -> String? = { nil },
        status: @escaping @Sendable () async -> Status
    ) {
        self.version = version
        self.runningVersion = runningVersion
        self.status = status
    }

    public func inspect() async -> NodeDependencyInspection {
        let status = await status()
        async let installed = version()
        async let running = status != .notNeeded ? runningVersion() : nil
        let reason: NodeDependencyFailureReason? =
            switch status {
            case .notNeeded, .idle, .serving: nil
            case .missing:
                .init(
                    code: .missingBinary,
                    message: "CoreDNS is not installed, so networks in this site get no DNS resolver. "
                        + "Run the agent's installer again to add it")
            case .unusable:
                .init(
                    code: .functionalProbeFailed,
                    message: "The agent can't use CoreDNS, so networks in this site get no DNS resolver. "
                        + "Check that ip and sysctl are installed, then restart the agent")
            case .failing(let count):
                .init(
                    code: .functionalProbeFailed,
                    message: "CoreDNS doesn't keep running (\(count) failed starts), so VMs on this host can't look up "
                        + "names. The agent's log says why")
            case .unconfigured(let failure):
                .init(
                    code: .functionalProbeFailed,
                    message: "The agent can't write CoreDNS's configuration, so names for VMs on this host are "
                        + "missing or out of date: \(failure)")
            }
        return NodeDependencyInspection(
            supervisorState: .notApplicable, installedVersion: await installed, compatibility: .compatible,
            functionalState: reason == nil ? .healthy : .unhealthy, reason: reason, isNeeded: status != .notNeeded
        ).reportingRunningVersion(status != .notNeeded ? await running : nil, software: "CoreDNS")
    }
}

/// Grafana Alloy, which sends this host's metrics and logs to Strato, and the
/// spiffe-helper that keeps its certificate current.
///
/// The installer can leave both out, and a host can have an Alloy that isn't
/// Strato's. Neither counts as a problem.
public struct AlloyDependencyModule: NodeDependencyModule {
    public static let service = "strato-alloy.service"
    /// What older installers wrote.
    public static let oldService = "alloy.service"
    public static let helperService = "spiffe-helper.service"

    public let id = NodeDependencyID.alloy
    public let role = NodeDependencyRole.telemetry
    public let affectedCapabilities: [NodeCapability] = []

    private let systemd: any SystemdControlling
    private let isOldServiceOurs: @Sendable () async -> Bool
    private let version: @Sendable (_ service: String) async -> String?
    private let runningVersion: @Sendable (_ service: String) async -> String?

    /// - Parameter isOldServiceOurs: Whether Strato's installer wrote `alloy.service`.
    public init(
        systemd: any SystemdControlling,
        isOldServiceOurs: @escaping @Sendable () async -> Bool,
        version: @escaping @Sendable (_ service: String) async -> String?,
        runningVersion: @escaping @Sendable (_ service: String) async -> String? = { _ in nil }
    ) {
        self.systemd = systemd
        self.isOldServiceOurs = isOldServiceOurs
        self.version = version
        self.runningVersion = runningVersion
    }

    /// Whether the text of `alloy.service` is what Strato's installer writes.
    public static func isOurs(unitFile: String) -> Bool {
        unitFile.contains("Description=Grafana Alloy (Strato host telemetry)")
    }

    public func inspect() async -> NodeDependencyInspection {
        var alloy = await systemd.inspect(unit: Self.service)
        if alloy.supervisorState == .missing, await isOldServiceOurs() {
            alloy = await systemd.inspect(unit: Self.oldService)
        }
        guard ![.missing, .unknown].contains(alloy.supervisorState) else {
            return NodeDependencyInspection(
                supervisorState: alloy.supervisorState, compatibility: .compatible, functionalState: .healthy,
                isNeeded: false)
        }

        let serviceName = alloy.name
        let isActive = alloy.supervisorState == .active
        async let installed = version(serviceName)
        async let running = isActive ? runningVersion(serviceName) : nil
        let helper = await systemd.inspect(unit: Self.helperService)
        var reason = Self.problem(alloy, effect: "this host's metrics and logs don't reach Strato")
        if reason == nil {
            reason = Self.problem(
                helper, effect: "Alloy's certificate isn't renewed, and metrics and logs stop when it expires")
        }
        return NodeDependencyInspection(
            supervisorState: alloy.supervisorState, installedVersion: await installed, compatibility: .compatible,
            functionalState: reason == nil ? .healthy : .unhealthy, reason: reason
        ).reportingRunningVersion(await running, software: "Alloy")
    }

    private static func problem(_ unit: SystemdUnitObservation, effect: String) -> NodeDependencyFailureReason? {
        let code: NodeDependencyFailureCode
        switch unit.supervisorState {
        case .failed: code = .failedUnit
        case .inactive: code = .inactiveUnit
        case .missing: return .init(code: .missingUnit, message: "\(unit.name) is not installed, so \(effect)")
        default: return nil
        }
        return .init(code: code, message: "\(unit.name) is \(unit.activeState), so \(effect)")
    }
}
