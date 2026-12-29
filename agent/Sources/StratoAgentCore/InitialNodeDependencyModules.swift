import Foundation
import StratoShared

public enum SPIREIdentityHealth: Sendable, Equatable {
    case ready(expiresAt: Date)
    case unavailable(String)
}

public enum SPIREIdentitySource: Sendable, Equatable {
    case workloadAPI
    case files
}

public struct NodeDependencyFunctionalHealth: Sendable, Equatable {
    public let state: NodeDependencyFunctionalState
    public let reason: NodeDependencyFailureReason?

    public init(state: NodeDependencyFunctionalState, reason: NodeDependencyFailureReason? = nil) {
        self.state = state
        self.reason = reason
    }

    public static let healthy = NodeDependencyFunctionalHealth(state: .healthy)
    /// A missing optional diagnostic remains visible without withdrawing the
    /// capability already proved by the service's functional APIs.
    public static func advisory(
        _ message: String,
        code: NodeDependencyFailureCode
    ) -> NodeDependencyFunctionalHealth {
        NodeDependencyFunctionalHealth(
            state: .healthy,
            reason: NodeDependencyFailureReason(code: code, message: message))
    }

    public static func unhealthy(
        _ message: String,
        code: NodeDependencyFailureCode = .functionalProbeFailed
    ) -> NodeDependencyFunctionalHealth {
        NodeDependencyFunctionalHealth(
            state: .unhealthy,
            reason: NodeDependencyFailureReason(code: code, message: message))
    }
}

public struct SPIRENodeDependencyModule: NodeDependencyModule {
    public let id = NodeDependencyID.spire
    public let role = NodeDependencyRole.identity
    public let affectedCapabilities = [NodeCapability.workloadIdentity]

    private let systemd: any SystemdControlling
    private let source: SPIREIdentitySource
    private let installMode: AgentInstallMode
    private let version: @Sendable () async -> String?
    private let runningVersion: @Sendable () async -> String?
    private let svid: @Sendable () async -> SPIREIdentityHealth
    private let now: @Sendable () -> Date

    public init(
        systemd: any SystemdControlling,
        source: SPIREIdentitySource = .workloadAPI,
        installMode: AgentInstallMode = .supervisedBinary,
        version: @escaping @Sendable () async -> String?,
        runningVersion: @escaping @Sendable () async -> String? = { nil },
        svid: @escaping @Sendable () async -> SPIREIdentityHealth,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.systemd = systemd
        self.source = source
        self.installMode = installMode
        self.version = version
        self.runningVersion = runningVersion
        self.svid = svid
        self.now = now
    }

    public func inspect() async -> NodeDependencyInspection {
        // File/container identity sources are not supervised here. The
        // local service is the only thing this daemon probe can identify.
        let isLocal = source == .workloadAPI && !installMode.isContainer
        async let observedVersion = isLocal ? runningVersion() : nil
        let inspection = await inspectService()
        let running = inspection.supervisorState == .active ? await observedVersion : nil
        return inspection.judged(by: .spireAgent, version: running ?? inspection.installedVersion)
            .reportingRunningVersion(running, software: "SPIRE agent")
    }

    private func inspectService() async -> NodeDependencyInspection {
        if source == .files {
            return identityInspection(
                supervisorState: .notApplicable,
                installedVersion: nil,
                identityHealth: await svid())
        }
        // The container marker explicitly puts SPIRE outside this process's
        // supervisor namespace. Do not run irrelevant systemd or local-binary
        // probes there; the mounted Workload API is authoritative.
        if installMode.isContainer {
            return identityInspection(
                supervisorState: .notApplicable,
                installedVersion: nil,
                identityHealth: await svid())
        }

        async let unit = systemd.inspect(unit: "spire-agent.service")
        async let installedVersion = version()
        async let identity = svid()
        let (supervisor, installed, identityHealth) = await (unit, installedVersion, identity)

        // A confirmed absent unit proves external supervision for a binary
        // install (for example, the --no-systemd flow). An inspection failure
        // alone must not select this path because SVIDManager may still hold a
        // cached SVID after a systemd-owned agent stops.
        if supervisor.loadState == "not-found",
            case .ready = identityHealth
        {
            return identityInspection(
                supervisorState: .notApplicable,
                installedVersion: installed,
                identityHealth: identityHealth)
        }

        guard supervisor.supervisorState != .missing else {
            return NodeDependencyInspection(
                supervisorState: .missing, installedVersion: installed,
                compatibility: installed == nil ? .unknown : .compatible,
                functionalState: .unhealthy,
                reason: .init(code: .missingUnit, message: "spire-agent.service is not installed"))
        }
        guard supervisor.supervisorState == .active else {
            let reason: NodeDependencyFailureReason =
                switch supervisor.supervisorState {
                case .failed:
                    .init(code: .failedUnit, message: "spire-agent.service is \(supervisor.activeState)")
                case .inactive:
                    .init(code: .inactiveUnit, message: "spire-agent.service is \(supervisor.activeState)")
                default:
                    .init(
                        code: .functionalProbeFailed,
                        message: "could not verify spire-agent.service state (load=\(supervisor.loadState), "
                            + "active=\(supervisor.activeState))")
                }
            return NodeDependencyInspection(
                supervisorState: supervisor.supervisorState, installedVersion: installed,
                compatibility: installed == nil ? .unknown : .compatible,
                functionalState: .unhealthy,
                reason: reason)
        }
        guard installed != nil else {
            return NodeDependencyInspection(
                supervisorState: .active,
                compatibility: .unknown,
                functionalState: .unhealthy,
                reason: .init(code: .missingBinary, message: "spire-agent executable is not installed"))
        }

        return identityInspection(
            supervisorState: .active,
            installedVersion: installed,
            identityHealth: identityHealth)
    }

    private func identityInspection(
        supervisorState: NodeDependencySupervisorState,
        installedVersion: String?,
        identityHealth: SPIREIdentityHealth
    ) -> NodeDependencyInspection {
        switch identityHealth {
        case .unavailable(let detail):
            return NodeDependencyInspection(
                supervisorState: supervisorState, installedVersion: installedVersion,
                compatibility: .compatible, functionalState: .unhealthy,
                reason: .init(code: .functionalProbeFailed, message: detail))
        case .ready(let expiresAt):
            let remaining = expiresAt.timeIntervalSince(now())
            if remaining <= 0 {
                return NodeDependencyInspection(
                    supervisorState: supervisorState, installedVersion: installedVersion,
                    compatibility: .compatible, functionalState: .unhealthy,
                    reason: .init(code: .functionalProbeFailed, message: "the current X.509 SVID is expired"))
            }
            if remaining < 300 {
                return NodeDependencyInspection(
                    supervisorState: supervisorState, installedVersion: installedVersion,
                    compatibility: .compatible, functionalState: .degraded,
                    reason: .init(
                        code: .functionalProbeFailed,
                        message: "the current X.509 SVID expires in less than five minutes"))
            }
            return NodeDependencyInspection(
                supervisorState: supervisorState, installedVersion: installedVersion,
                compatibility: .compatible, functionalState: .healthy)
        }
    }
}

public struct LibvirtNodeDependencyModule: NodeDependencyModule {
    public let id = NodeDependencyID.libvirt
    public let role = NodeDependencyRole.compute
    public let affectedCapabilities = [NodeCapability.qemuPlacement]

    private let systemd: any SystemdControlling
    private let installedVersion: @Sendable () async -> String?
    private let probe: @Sendable () async -> LibvirtProbe.Status

    public init(
        systemd: any SystemdControlling,
        installedVersion: @escaping @Sendable () async -> String? = { nil },
        probe: @escaping @Sendable () async -> LibvirtProbe.Status = { await LibvirtProbe.probe() }
    ) {
        self.systemd = systemd
        self.installedVersion = installedVersion
        self.probe = probe
    }

    public func inspect() async -> NodeDependencyInspection {
        async let unit = systemd.discoverFirst(units: ["virtqemud.socket", "libvirtd.socket"])
        async let clientVersion = installedVersion()
        async let probeStatus = probe()
        let (supervisor, installed, libvirt) = await (unit, clientVersion, probeStatus)
        switch libvirt {
        case .clientMissing:
            return NodeDependencyInspection(
                supervisorState: supervisor.supervisorState,
                installedVersion: installed,
                compatibility: .unknown, functionalState: .unhealthy,
                reason: .init(code: .missingBinary, message: "virsh is not installed"))
        case .unreachable(let detail):
            let state = supervisor.supervisorState
            return NodeDependencyInspection(
                supervisorState: state, installedVersion: installed,
                compatibility: .unknown, functionalState: .unhealthy,
                reason: .init(
                    code: state == .missing
                        ? .missingUnit
                        : state == .failed
                            ? .failedUnit
                            : state == .inactive ? .inactiveUnit : .functionalProbeFailed,
                    message: detail))
        case .unrecognizedOutput(let detail):
            return NodeDependencyInspection(
                supervisorState: supervisor.supervisorState,
                installedVersion: installed,
                compatibility: .unknown, functionalState: .unhealthy,
                reason: .init(code: .malformedOutput, message: detail))
        case .reachable(let daemonVersion):
            // Unlike the cached SPIRE SVID, this is a live daemon probe. It is
            // authoritative when no local unit exists or systemd inspection is
            // unavailable (for example, a container agent using the host's
            // mounted libvirt socket). A known loaded unit remains functional
            // evidence and must be active.
            let effectiveSupervisor: NodeDependencySupervisorState =
                supervisor.supervisorState == .missing || supervisor.supervisorState == .unknown
                ? .notApplicable : supervisor.supervisorState
            guard daemonVersion >= LibvirtProbe.minimumVersion else {
                return NodeDependencyInspection(
                    supervisorState: effectiveSupervisor,
                    installedVersion: installed,
                    daemonVersion: daemonVersion.description,
                    compatibility: .incompatible, functionalState: .healthy,
                    reason: .init(
                        code: .incompatibleVersion,
                        message: "libvirt \(daemonVersion) is older than required \(LibvirtProbe.minimumVersion)"))
            }
            guard effectiveSupervisor == .active || effectiveSupervisor == .notApplicable else {
                let code: NodeDependencyFailureCode =
                    effectiveSupervisor == .failed
                    ? .failedUnit
                    : effectiveSupervisor == .inactive ? .inactiveUnit : .functionalProbeFailed
                return NodeDependencyInspection(
                    supervisorState: effectiveSupervisor,
                    installedVersion: installed,
                    daemonVersion: daemonVersion.description,
                    compatibility: .compatible, functionalState: .unhealthy,
                    reason: .init(
                        code: code,
                        message: "\(supervisor.name) is \(supervisor.activeState)"))
            }
            return NodeDependencyInspection(
                supervisorState: effectiveSupervisor,
                installedVersion: installed,
                daemonVersion: daemonVersion.description,
                compatibility: .compatible, functionalState: .healthy)
        }
    }
}

/// This host's connection to its site's outside network (STR-434). It affects no
/// capability: a VM still runs here without one, but its floating IP doesn't work.
public struct SiteUplinkDependencyModule: NodeDependencyModule {
    public let id = NodeDependencyID.siteUplink
    public let role = NodeDependencyRole.networking
    public let ownership = NodeDependencyOwnership.reconcile
    public let affectedCapabilities: [NodeCapability] = []

    private let status: @Sendable () async -> HostUplinkStatus

    public init(status: @escaping @Sendable () async -> HostUplinkStatus) {
        self.status = status
    }

    public func inspect() async -> NodeDependencyInspection {
        let status = await status()
        var reason: NodeDependencyFailureReason?
        if case .failed(let message) = status {
            reason = NodeDependencyFailureReason(code: .functionalProbeFailed, message: message)
        }
        return NodeDependencyInspection(
            supervisorState: .notApplicable, compatibility: .compatible,
            functionalState: reason == nil ? .healthy : .unhealthy, reason: reason,
            isNeeded: status != .notNeeded)
    }
}

public struct OVNOVSNodeDependencyModule: NodeDependencyModule {
    public let id = NodeDependencyID.ovnOvs
    public let role = NodeDependencyRole.networking
    public let affectedCapabilities: [NodeCapability] = [
        .overlayNetworking, .sandboxNetworking, .networkResolver,
    ]

    private let systemd: any SystemdControlling
    private let ovsVersion: @Sendable () async -> String?
    private let ovnVersion: @Sendable () async -> String?
    private let ovsRunningVersion: @Sendable () async -> String?
    private let ovnRunningVersion: @Sendable () async -> String?
    private let centralVersion: @Sendable () async -> String?
    private let functional: @Sendable () async -> NodeDependencyFunctionalHealth

    /// - Parameter centralVersion: The version of the site's running `ovn-northd`.
    public init(
        systemd: any SystemdControlling,
        ovsVersion: @escaping @Sendable () async -> String?,
        ovnVersion: @escaping @Sendable () async -> String?,
        ovsRunningVersion: @escaping @Sendable () async -> String? = { nil },
        ovnRunningVersion: @escaping @Sendable () async -> String? = { nil },
        centralVersion: @escaping @Sendable () async -> String? = { nil },
        functional: @escaping @Sendable () async -> NodeDependencyFunctionalHealth
    ) {
        self.systemd = systemd
        self.ovsVersion = ovsVersion
        self.ovnVersion = ovnVersion
        self.ovsRunningVersion = ovsRunningVersion
        self.ovnRunningVersion = ovnRunningVersion
        self.centralVersion = centralVersion
        self.functional = functional
    }

    public func inspect() async -> NodeDependencyInspection {
        async let ovsUnit = systemd.discoverFirst(
            units: ["openvswitch-switch.service", "ovs-vswitchd.service"])
        async let ovnUnit = systemd.discoverFirst(
            units: ["ovn-host.service", "ovn-controller.service"])
        async let installedOVS = ovsVersion()
        async let installedOVN = ovnVersion()
        async let live = functional()
        async let runningOVS = ovsRunningVersion()
        async let runningOVN = ovnRunningVersion()
        let (ovsSupervisor, ovnSupervisor, ovs, ovn, health, ovsRunning, ovnRunning) = await (
            ovsUnit, ovnUnit, installedOVS, installedOVN, live, runningOVS, runningOVN
        )
        let supervisors = [ovsSupervisor.supervisorState, ovnSupervisor.supervisorState]
        let aggregate: NodeDependencySupervisorState = {
            if supervisors.contains(.missing) { return .missing }
            if supervisors.contains(.failed) { return .failed }
            if supervisors.contains(.inactive) { return .inactive }
            if supervisors.contains(.activating) { return .activating }
            if supervisors.allSatisfy({ $0 == .active }) { return .active }
            return .unknown
        }()
        let combinedVersion = [ovs.map { "OVS \($0)" }, ovn.map { "OVN \($0)" }]
            .compactMap { $0 }.joined(separator: ", ")

        let runningVersions = [ovsRunning.map { "OVS \($0)" }, ovnRunning.map { "OVN \($0)" }]
            .compactMap { $0 }.joined(separator: ", ")
        let daemonVersion = runningVersions.isEmpty ? nil : runningVersions
        let comparisons = [
            DependencyRunningVersion(software: "OVS", installed: ovs, running: ovsRunning),
            DependencyRunningVersion(software: "OVN controller", installed: ovn, running: ovnRunning),
        ]
        if ovs == nil || ovn == nil {
            return NodeDependencyInspection(
                supervisorState: aggregate,
                installedVersion: combinedVersion.isEmpty ? nil : combinedVersion,
                compatibility: .unknown, functionalState: .unhealthy,
                reason: .init(
                    code: .missingBinary,
                    message: "OVS or OVN version executable is missing or returned malformed output")
            ).reportingRunningVersion(daemonVersion, comparisons: comparisons)
        }
        if aggregate != .active {
            return NodeDependencyInspection(
                supervisorState: aggregate, installedVersion: combinedVersion,
                compatibility: .compatible, functionalState: .unhealthy,
                reason: .init(
                    code: aggregate == .missing
                        ? .missingUnit
                        : aggregate == .failed ? .failedUnit : .inactiveUnit,
                    message: "OVS/OVN supervisor is \(aggregate.protocolValue)")
            ).reportingRunningVersion(daemonVersion, comparisons: comparisons)
        }
        let central = health.state == .healthy ? await centralVersion() : nil
        return NodeDependencyInspection(
            supervisorState: .active, installedVersion: combinedVersion,
            compatibility: .compatible, functionalState: health.state,
            reason: health.reason
        )
        .judged(by: .ovs, version: ovsRunning ?? ovs)
        .judged(by: .ovnHost, version: ovnRunning ?? ovn)
        .judged(by: .ovnCentral, version: central)
        .reportingRunningVersion(daemonVersion, comparisons: comparisons)
    }
}

public struct SimulatedNodeDependencyModule: NodeDependencyModule {
    public let id: NodeDependencyID
    public let role: NodeDependencyRole
    public let affectedCapabilities: [NodeCapability]

    public init(id: NodeDependencyID, role: NodeDependencyRole, affectedCapabilities: [NodeCapability]) {
        self.id = id
        self.role = role
        self.affectedCapabilities = affectedCapabilities
    }

    public func inspect() async -> NodeDependencyInspection {
        NodeDependencyInspection(
            supervisorState: .notApplicable, installedVersion: "simulation",
            compatibility: .compatible, functionalState: .healthy)
    }
}

/// Observation-only proof that this host can act as a Ceph client.
///
/// There is deliberately no Ceph unit to supervise: bring-your-own mode runs
/// no monitor, manager, or OSD here. Cluster and credential reachability are
/// proved again by each scoped backend operation; this module gates placement
/// on the host-side client toolchain being present and executable.
public struct CephClientNodeDependencyModule: NodeDependencyModule {
    /// Namespaced RBD source names (`pool/namespace/image`) were added in
    /// libvirt 11.6. Keep the host-wide QEMU floor at 11.5, but fail Ceph
    /// placement closed on a QEMU-configured attach host with a reachable older
    /// daemon. A Firecracker-only host uses krbd and must not lose Ceph merely
    /// because an installed but unused libvirt daemon is older.
    public static let minimumNamespacedRBDLibvirtVersion = HostSoftwareCatalog.minimumNamespacedRBDLibvirt

    public let id = NodeDependencyID.cephClient
    public let role = NodeDependencyRole.storage
    public let affectedCapabilities = [NodeCapability.cephVolumes]

    private let version: @Sendable () async -> String?
    private let libvirt: @Sendable () async -> LibvirtProbe.Status?
    private let qemuAttachmentsEnabled: Bool
    private let functional: @Sendable () async -> NodeDependencyFunctionalHealth

    public init(
        version: @escaping @Sendable () async -> String?,
        libvirt: @escaping @Sendable () async -> LibvirtProbe.Status? = { nil },
        qemuAttachmentsEnabled: Bool = true,
        functional: @escaping @Sendable () async -> NodeDependencyFunctionalHealth = { .healthy }
    ) {
        self.version = version
        self.libvirt = libvirt
        self.qemuAttachmentsEnabled = qemuAttachmentsEnabled
        self.functional = functional
    }

    public func inspect() async -> NodeDependencyInspection {
        guard let installedVersion = await version() else {
            return NodeDependencyInspection(
                supervisorState: .missing,
                compatibility: .incompatible,
                functionalState: .unhealthy,
                reason: NodeDependencyFailureReason(
                    code: .missingBinary,
                    message: "Ceph RBD client tooling is not installed"))
        }
        let health = await functional()
        if qemuAttachmentsEnabled,
            case .reachable(let daemonVersion) = await libvirt(),
            daemonVersion < Self.minimumNamespacedRBDLibvirtVersion
        {
            return NodeDependencyInspection(
                supervisorState: .notApplicable,
                installedVersion: installedVersion,
                daemonVersion: daemonVersion.description,
                compatibility: .incompatible,
                functionalState: .unhealthy,
                reason: NodeDependencyFailureReason(
                    code: .incompatibleVersion,
                    message:
                        "libvirt \(daemonVersion) cannot attach namespaced Ceph RBD images; version \(Self.minimumNamespacedRBDLibvirtVersion) or newer is required"
                ))
        }
        return NodeDependencyInspection(
            supervisorState: .notApplicable,
            installedVersion: installedVersion,
            compatibility: .compatible,
            functionalState: health.state,
            reason: health.reason)
    }
}
