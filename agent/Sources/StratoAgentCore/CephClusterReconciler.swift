import Foundation
import Logging
import StratoShared

/// How far this host's `cephadm bootstrap` got. Kept on disk, because an agent
/// that restarts in between has to know whether what it finds is a cluster or
/// the remains of an attempt.
public struct CephBootstrapRecord: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        case creating
        case created
        /// It was reported, so the control plane may know it. Its answer is still
        /// out, and may get lost.
        case reported
        /// The control plane knows the cluster, so it may hold data by now.
        case inUse
    }

    /// Strato's own ID for the cluster. It keeps it when it gives up an attempt
    /// and starts over with another FSID.
    public let clusterID: String
    public let fsid: String
    public var state: State

    public init(clusterID: String, fsid: String, state: State) {
        self.clusterID = clusterID
        self.fsid = fsid
        self.state = state
    }
}

public struct CephHostAddress: Sendable, Equatable {
    public let ip: String
    /// The network the address is in, in CIDR notation.
    public let network: String

    public init(ip: String, network: String) {
        self.ip = ip
        self.network = network
    }
}

/// The host, as `CephClusterReconciler` uses it.
public protocol CephClusterHosting: Sendable {
    /// What this host lacks to run Ceph's daemons. Empty when nothing.
    func missingPrerequisites() async -> [String]
    /// What `hostname` prints. Ceph's orchestrator compares it.
    func hostname() async -> String
    /// Where the site's other hosts reach this one.
    func address() async -> CephHostAddress?

    func authorizedOrchestratorKey() async throws -> String?
    func authorizeOrchestrator(key: String) async throws

    func bootstrapRecord() async throws -> CephBootstrapRecord?
    func save(_ record: CephBootstrapRecord?) async throws
    /// The FSIDs of the clusters that have daemons or data on this host.
    func localClusters() async throws -> Set<String>
    /// Whether a `cephadm bootstrap` for the cluster still runs. It outlives the
    /// agent that started it.
    func isBootstrapRunning(fsid: String) async throws -> Bool
    func pullImage(_ image: String) async throws
    func bootstrap(_ plan: CephBootstrapPlan) async throws
    /// Removes the daemons and files of a cluster from this host. Only for one
    /// that never held any data.
    func removeCluster(fsid: String) async throws

    /// Runs `ceph` as the cluster's administrator and returns what it printed.
    func ceph(_ arguments: [String], fsid: String) async throws -> Data
}

/// What `cephadm bootstrap` needs to know.
public struct CephBootstrapPlan: Sendable, Equatable {
    public let fsid: String
    public let image: String
    public let address: String
    public let clusterNetwork: String?

    public init(fsid: String, image: String, address: String, clusterNetwork: String?) {
        self.fsid = fsid
        self.image = image
        self.address = address
        self.clusterNetwork = clusterNetwork
    }

    /// The settings the first monitor starts with. Traffic between hosts is
    /// encrypted from the start, and the older protocol that can't do that is off.
    /// Otherwise cephadm lets the disks' daemons share 70% of a host's memory, which
    /// here belongs to VMs. Without it each takes Ceph's default of 4 GiB.
    var initialConfig: String {
        let modes = ["ms_cluster_mode", "ms_service_mode", "ms_client_mode"]
        let monModes = modes.map { $0.replacing("ms_", with: "ms_mon_") }
        return
            (["[global]", "ms_bind_msgr1 = false"] + (modes + monModes).map { "\($0) = secure" }
            + ["[osd]", "osd_memory_target_autotune = false"])
            .joined(separator: "\n") + "\n"
    }

    /// The monitor's address in Ceph's own form, for messenger v2 alone.
    var monAddress: String {
        "[v2:\(address.contains(":") ? "[\(address)]" : address):3300]"
    }
}

public enum CephClusterError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case missingPrerequisites([String])
    case noAddress
    case otherCluster(String)
    case lostCluster(String)
    case bootstrapHangs(String)
    case notAdministrator
    case withdrawn
    case invalidKey
    case commandFailed(String)
    case unexpectedOutput(String)

    public var description: String {
        switch self {
        case .missingPrerequisites(let problems): "This host can't run Ceph: \(problems.joined(separator: "; "))"
        case .noAddress:
            "The agent can't tell at which address the site's other hosts reach this one. Set ovn_encap_ip in its "
                + "configuration"
        case .otherCluster(let fsid):
            "This host already runs daemons of another Ceph cluster (\(fsid)). Remove them with "
                + "'cephadm rm-cluster --fsid \(fsid) --force' if nobody needs them, or make another host the "
                + "storage controller"
        case .lostCluster(let fsid):
            "This host created the Ceph cluster \(fsid), but its files are gone from /var/lib/ceph"
        case .bootstrapHangs(let fsid):
            "An earlier 'cephadm bootstrap' of the cluster \(fsid) doesn't end. Stop it on this host"
        case .notAdministrator: "This host has no admin keyring for the site's Ceph cluster"
        case .withdrawn: "The site's Ceph cluster was given up before this host created it"
        case .invalidKey: "The control plane sent something that isn't an SSH public key"
        case .commandFailed(let reason): reason
        case .unexpectedOutput(let reason): reason
        }
    }
    public var errorDescription: String? { description }
}

/// Does this host's part for the Ceph cluster that Strato runs at the site
/// (STR-157, ADR 0002).
///
/// Every host lets the cluster's orchestrator in over SSH. The storage
/// controller also creates the cluster and reports how it is.
public actor CephClusterReconciler {
    /// How long to leave the bootstrap alone after it failed. A try pulls images
    /// and starts daemons, and what stops it is rarely gone a minute later.
    static let bootstrapRetryDelay: Duration = .seconds(300)
    /// How long to wait for a bootstrap that an earlier run of the agent started.
    static let bootstrapLimit: Duration = .seconds(1800)
    /// Each look at the cluster starts a container.
    static let statusInterval: Duration = .seconds(30)

    private let host: any CephClusterHosting
    private let logger: Logger
    private let now: @Sendable () -> ContinuousClock.Instant
    /// Called when something worth telling the control plane right away changed.
    private let onChange: @Sendable () async -> Void

    private var desired: DesiredCephCluster?
    private var work: Task<Void, Never>?
    private var hasPendingWork = false
    private var bootstrapFailure:
        (fsid: String, generation: Int64, error: CephClusterError, at: ContinuousClock.Instant)?
    private var lastLook: (clusterID: String, at: ContinuousClock.Instant)?
    private var followUp: Task<Void, Never>?
    public private(set) var observed: ObservedCephCluster?

    public init(
        host: any CephClusterHosting, now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        logger: Logger, onChange: @escaping @Sendable () async -> Void = {}
    ) {
        self.host = host
        self.now = now
        self.logger = logger
        self.onChange = onChange
    }

    /// Whether the site's cluster wants this host.
    public var isNeeded: Bool { desired != nil }

    /// Called on every sync. Creating a cluster takes minutes, so the work goes
    /// on in the background.
    public func apply(_ desired: DesiredCephCluster?) {
        if let current = self.desired, let desired, current.clusterID == desired.clusterID,
            desired.generation < current.generation
        {
            return
        }
        self.desired = desired
        guard let desired else {
            // What runs here keeps running. It is just no longer reported.
            observed = nil
            return
        }
        // Ceph writes FSIDs, which name directories, in lower case.
        self.desired?.fsid = desired.fsid.lowercased()
        start()
    }

    private func start() {
        hasPendingWork = true
        guard work == nil else { return }
        work = Task { await self.run() }
    }

    /// Waits until everything that was applied has been worked off.
    func settle() async { await work?.value }

    private func run() async {
        while hasPendingWork, let desired {
            hasPendingWork = false
            await reconcile(desired)
        }
        work = nil
        guard followUp == nil, let interval = followUpInterval else { return }
        followUp = Task { [weak self] in
            try? await Task.sleep(for: interval)
            await self?.followUpNow()
        }
    }

    /// When to look again without being asked. Syncs come only when something
    /// changed, which says nothing about the cluster's health.
    private var followUpInterval: Duration? {
        desired?.hasController == true ? Self.statusInterval : nil
    }

    private func followUpNow() {
        followUp = nil
        start()
    }

    private func reconcile(_ desired: DesiredCephCluster) async {
        var report = await identity(for: desired)
        do {
            let missing = await host.missingPrerequisites()
            guard missing.isEmpty else { throw CephClusterError.missingPrerequisites(missing) }
            try await removeAbandonedAttempt(desired, report: report)
            if let controller = desired.optionalController {
                let current = observed?.clusterID == desired.clusterID ? observed?.optionalController : nil
                report.optionalController = current
                if let look = try await control(desired, controller, report: report) { report.controller = look }
            }
            // The storage controller learns the key before anyone else does.
            if let key = desired.optionalOrchestratorKey ?? report.optionalController?.orchestratorKey {
                try await authorize(key)
                report.orchestratorKey = key
            }
            report.observedGeneration = desired.generation
        } catch {
            // What the cluster was like before says nothing about it now.
            if report.hasController { report.controller.clearStatus() }
            fail(&report, desired, (error as? CephClusterError)?.description ?? error.localizedDescription)
        }
        await publish(report, for: desired)
    }

    private func fail(_ report: inout ObservedCephCluster, _ desired: DesiredCephCluster, _ reason: String) {
        report.lastError = reason
        report.failedGeneration = desired.generation
        if observed?.optionalLastError != reason {
            logger.error("This host's part in the site's Ceph cluster failed: \(reason)")
        }
    }

    /// What is true of the host whatever comes of the rest.
    private func identity(for desired: DesiredCephCluster) async -> ObservedCephCluster {
        let known = observed?.clusterID == desired.clusterID ? observed : nil
        let address = await host.address()
        return ObservedCephCluster(
            clusterId: desired.clusterID, observedGeneration: known?.observedGeneration ?? 0,
            hostname: await host.hostname(), address: address?.ip, network: address?.network,
            orchestratorKey: try? await host.authorizedOrchestratorKey())
    }

    /// Notes that the control plane may take the cluster for the site's from here
    /// on. An operator may then have Strato forget it without losing it. Returns
    /// whether it is still wanted. If not, nobody has heard of it.
    private func noteReport(of desired: DesiredCephCluster) async throws -> Bool {
        if var record = try await host.bootstrapRecord(), record.fsid == desired.fsid, record.state == .created {
            record.state = .reported
            try await host.save(record)
            guard self.desired?.clusterID == desired.clusterID else {
                record.state = .created
                try await host.save(record)
                return false
            }
        }
        return self.desired?.clusterID == desired.clusterID
    }

    private func publish(_ report: ObservedCephCluster, for desired: DesiredCephCluster) async {
        // The site may have no cluster anymore, or another one.
        guard self.desired?.clusterID == desired.clusterID else { return }
        var report = report
        if report.hasController {
            do {
                guard try await noteReport(of: desired) else { return }
            } catch {
                report.clearController()
                fail(&report, desired, error.localizedDescription)
            }
        }
        var (old, new) = (observed, report)
        // Numbers that change all the time can wait for the next report.
        old?.controller.clearStatus()
        new.controller.clearStatus()
        observed = report
        if old != new { await onChange() }
    }

    private func authorize(_ key: String) async throws {
        guard OrchestratorKeyFile.isKey(key) else { throw CephClusterError.invalidKey }
        guard try await host.authorizedOrchestratorKey() != key else { return }
        try await host.authorizeOrchestrator(key: key)
        logger.notice("Allowed the orchestrator of the site's Ceph cluster to log in as root over SSH")
    }

    // MARK: Storage controller

    /// Creates the cluster if need be and looks at it. Nil when the last look is
    /// recent enough.
    private func control(
        _ desired: DesiredCephCluster, _ controller: DesiredCephController, report: ObservedCephCluster
    ) async throws -> ObservedCephController? {
        try await ensureCluster(desired, controller, report: report)
        if let lastLook, lastLook.clusterID == desired.clusterID, report.hasController,
            now() < lastLook.at + Self.statusInterval
        {
            return nil
        }
        let fsid = desired.fsid
        let key = try CephOutput.orchestratorKey(await host.ceph(["cephadm", "get-pub-key"], fsid: fsid))
        let endpoints = try CephOutput.monEndpoints(await host.ceph(["mon", "dump", "--format", "json"], fsid: fsid))
        let status = try CephOutput.status(await host.ceph(["status", "--format", "json"], fsid: fsid))
        lastLook = (desired.clusterID, now())
        return ObservedCephController(
            fsid: fsid, orchestratorKey: key, monEndpoints: endpoints, status: status)
    }

    private func ensureCluster(
        _ desired: DesiredCephCluster, _ controller: DesiredCephController, report: ObservedCephCluster
    ) async throws {
        let fsid = desired.fsid
        let record = try await host.bootstrapRecord()
        let local = try await host.localClusters()
        if var record, record.fsid == fsid, record.state != .creating {
            guard local.contains(fsid) else { throw CephClusterError.lostCluster(fsid) }
            if !controller.needsBootstrap, record.state != .inUse {
                record.state = .inUse
                try await host.save(record)
            }
            return
        }
        // A cluster that exists is never created again, whatever this host has.
        guard controller.needsBootstrap else {
            guard local.contains(fsid) else { throw CephClusterError.notAdministrator }
            return
        }
        if let bootstrapFailure, bootstrapFailure.fsid == fsid, bootstrapFailure.generation == desired.generation,
            now() < bootstrapFailure.at + Self.bootstrapRetryDelay
        {
            throw bootstrapFailure.error
        }
        do {
            try await bootstrap(desired, controller, record: record, local: local, report: report)
            bootstrapFailure = nil
        } catch {
            let failure = error as? CephClusterError ?? .commandFailed(error.localizedDescription)
            bootstrapFailure = (fsid, desired.generation, failure, now())
            throw failure
        }
    }

    private func bootstrap(
        _ desired: DesiredCephCluster, _ controller: DesiredCephController, record: CephBootstrapRecord?,
        local: Set<String>, report: ObservedCephCluster
    ) async throws {
        let fsid = desired.fsid
        guard let address = report.optionalAddress else { throw CephClusterError.noAddress }
        var remains: String?
        if let record, record.state == .creating || record.state == .created {
            try await waitForBootstrap(of: record.fsid, report: report)
            // Nobody else has heard of it. This may also be one that was canceled
            // just before it was done.
            if try await host.localClusters().contains(record.fsid) { remains = record.fsid }
        }
        if let other = local.first(where: { $0 != remains }) { throw CephClusterError.otherCluster(other) }
        if let remains {
            await announce("removing an earlier attempt", report)
            logger.notice(
                "Removing what an interrupted cephadm bootstrap left behind", metadata: ["fsid": "\(remains)"])
            try await host.removeCluster(fsid: remains)
        }

        await announce("pulling Ceph's container image", report)
        try await host.pullImage(controller.containerImage)
        // That takes minutes, in which the cluster may have been canceled.
        guard let current = self.desired, current.fsid == fsid, current.optionalController?.needsBootstrap == true
        else { throw CephClusterError.withdrawn }

        await announce("creating the cluster", report)
        logger.notice("Creating the site's Ceph cluster", metadata: ["fsid": "\(fsid)", "monitor": "\(address)"])
        try await host.save(CephBootstrapRecord(clusterID: desired.clusterID, fsid: fsid, state: .creating))
        try await host.bootstrap(
            CephBootstrapPlan(
                fsid: fsid, image: controller.containerImage, address: address,
                clusterNetwork: controller.optionalClusterNetwork))
        try await host.save(CephBootstrapRecord(clusterID: desired.clusterID, fsid: fsid, state: .created))
        logger.notice("Created the site's Ceph cluster", metadata: ["fsid": "\(fsid)"])
    }

    /// Removes the cluster this host was creating when the control plane, which
    /// never saw it, started over with another FSID. It can't hold any data: disks
    /// are added only to a cluster that the control plane knows.
    private func removeAbandonedAttempt(_ desired: DesiredCephCluster, report: ObservedCephCluster) async throws {
        guard let record = try await host.bootstrapRecord(), record.clusterID == desired.clusterID,
            record.fsid != desired.fsid, record.state != .inUse
        else { return }
        try await waitForBootstrap(of: record.fsid, report: report)
        if try await host.localClusters().contains(record.fsid) {
            await announce("removing an earlier attempt", report)
            logger.notice("Removing a Ceph cluster that was given up", metadata: ["fsid": "\(record.fsid)"])
            try await host.removeCluster(fsid: record.fsid)
        }
        try await host.save(nil)
    }

    private func waitForBootstrap(of fsid: String, report: ObservedCephCluster) async throws {
        let deadline = now() + Self.bootstrapLimit
        guard try await host.isBootstrapRunning(fsid: fsid) else { return }
        await announce("waiting for an earlier attempt to end", report)
        repeat {
            guard now() < deadline else { throw CephClusterError.bootstrapHangs(fsid) }
            try await Task.sleep(for: .seconds(5))
        } while try await host.isBootstrapRunning(fsid: fsid)
    }

    private func announce(_ phase: String, _ report: ObservedCephCluster) async {
        guard desired?.clusterID == report.clusterID else { return }
        var report = report
        report.phase = phase
        observed = report
        await onChange()
    }
}
