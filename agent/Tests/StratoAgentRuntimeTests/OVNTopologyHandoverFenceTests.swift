#if os(Linux)
import Foundation
import Logging
import NIOPosix
import StratoAgentCore
import StratoShared
import SwiftOVN
import Testing

@testable import StratoAgentRuntime

/// STR-378: two agents writing one site's northbound database across a change
/// of network controller. Each test runs a real `ovsdb-server` with the OVN
/// northbound schema, because the fence is enforced by the server — a `wait`
/// that commits or aborts with the writes it rides with — and a stub that only
/// replays scripted replies could not show that the old controller's writes
/// were actually rejected.
///
/// Needs `ovsdb-server`, `ovsdb-tool` and `ovn-nb.ovsschema` (Debian/Ubuntu:
/// `apt-get install ovn-central`), or their locations in `STRATO_OVSDB_SERVER`,
/// `STRATO_OVSDB_TOOL` and `STRATO_OVN_NB_SCHEMA`; skipped without them.
@Suite(
    "OVN topology handover fence", .serialized, .timeLimit(.minutes(2)),
    .enabled(if: RealNorthbound.isAvailable, "ovsdb-server and the OVN NB schema are not installed"))
final class OVNTopologyHandoverFenceTests {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    deinit {
        // Never `syncShutdownGracefully()` from a test's deinit.
        group.shutdownGracefully { _ in }
    }

    /// A network that needs only northbound objects: no uplink, DHCP, DNS,
    /// metadata or resolver, so a pass touches nothing on the host.
    private func network(_ id: UUID, key: String, octet: Int, generation: Int64 = 1) -> DesiredNetworkState {
        DesiredNetworkState(
            networkId: id, name: key, subnet: "10.\(octet).0.0/24", gateway: "10.\(octet).0.1",
            routerKey: key, externalAccess: false, generation: generation)
    }

    // MARK: - The issue's sequence

    /// The overlap the issue describes, step for step: A is admitted as
    /// controller and pauses before enumerating topology; the site is
    /// reassigned to B, which writes topology for a new network M; A resumes,
    /// observes the shared objects and computes teardown from its older desired
    /// set, which omits M. Every one of A's deletions must be rejected.
    @Test("A paused controller resuming after handover cannot tear down its successor's topology")
    func pausedControllerCannotTearDownSuccessorTopology() async throws {
        try await withNorthbound { northbound in
            let (a, b) = (try await northbound.agent(), try await northbound.agent())
            let n1 = network(UUID(), key: "n1", octet: 1)
            let m = network(UUID(), key: "m", octet: 2)

            // A is the controller (epoch 1) and has converged N1.
            let first = await a.reconcile([n1], epoch: 1)
            #expect(first.networks?.map(\.status) == [.active])

            // A starts its next pass: admitted under epoch 1, then pauses.
            #expect(await a.admitTopologyWriter(epoch: 1) == .fenced(epoch: 1))

            // Reassignment: B is the controller at epoch 2 and realizes M.
            let promoted = await b.reconcile([n1, m], epoch: 2)
            #expect(promoted.networks?.map(\.status) == [.active, .active])
            let mTopology = NetworkReconciler.plan(networks: [m]).expectedTopology
            #expect(try await northbound.topology().contains(mTopology))

            // A resumes the pass it was admitted to, with its old desired set.
            let failures = try await a.withTopologyFence(1) {
                try await NetworkReconciler.reconcile(networks: [n1], actuator: a, logger: Logger(label: "a"))
            }

            // The deletions were rejected by the server: M is intact. (Whether
            // A also *reports* them depends on the removal adapters surfacing
            // errors, which is STR-377's change; any failure reported here
            // must be the fence.)
            #expect(try await northbound.topology().contains(mTopology), "B's topology for M must survive")
            #expect(failures.allSatisfy { $0.message.contains("fenced") }, "\(failures.map(\.message))")
            #expect(try await northbound.storedEpoch() == 2)

            // And A's next pass is refused at admission, before any write.
            let next = await a.reconcile([n1], epoch: 1)
            #expect(next.networks?.first?.failureClassification == .blocked)
            #expect(try await northbound.topology().contains(mTopology))
        }
    }

    /// The hazard the fence closes, shown without it: the same stale pass,
    /// unfenced, destroys the successor's network. If this stops failing the
    /// way it does, the test above no longer proves anything.
    @Test("Without the fence, the same stale pass destroys the successor's topology")
    func unfencedStalePassDestroysSuccessorTopology() async throws {
        try await withNorthbound { northbound in
            let (a, b) = (try await northbound.agent(), try await northbound.agent())
            let n1 = network(UUID(), key: "n1", octet: 1)
            let m = network(UUID(), key: "m", octet: 2)
            _ = await b.reconcile([n1, m], epoch: 2)
            let mTopology = NetworkReconciler.plan(networks: [m]).expectedTopology
            #expect(try await northbound.topology().contains(mTopology))

            let failures = try await NetworkReconciler.reconcile(
                networks: [n1], actuator: a, logger: Logger(label: "a"))

            #expect(failures.isEmpty)
            #expect(try await northbound.topology().isDisjoint(with: mTopology))
        }
    }

    // MARK: - Admission

    @Test("A superseded controller's whole pass writes no topology and reports its networks blocked")
    func supersededControllerWritesNothing() async throws {
        try await withNorthbound { northbound in
            let (a, b) = (try await northbound.agent(), try await northbound.agent())
            let n1 = network(UUID(), key: "n1", octet: 1)
            let m = network(UUID(), key: "m", octet: 2)
            _ = await b.reconcile([n1, m], epoch: 2)
            let before = try await northbound.topology()

            // A still believes it is the controller, at the older epoch, and
            // has a newer generation of N1 plus no M.
            let n1Next = network(n1.networkUUID, key: "n1", octet: 9, generation: 2)
            let outcome = await a.reconcile([n1Next], epoch: 1)

            let observed = try #require(outcome.networks?.first)
            #expect(observed.status == .error)
            #expect(observed.failedGeneration == 2)
            #expect(observed.failureClassification == .blocked)
            #expect(observed.lastError.contains("newer network controller"))
            #expect(try await northbound.topology() == before)
            #expect(try await northbound.storedEpoch() == 2)
        }
    }

    /// Reassigning back to A gives it a newer epoch than B's, so authority
    /// returns to A and B is the one fenced out — the epoch orders tenures,
    /// not agents.
    @Test("Handing authority back fences out the intermediate controller")
    func handingAuthorityBackFencesIntermediateController() async throws {
        try await withNorthbound { northbound in
            let (a, b) = (try await northbound.agent(), try await northbound.agent())
            let n1 = network(UUID(), key: "n1", octet: 1)
            let m = network(UUID(), key: "m", octet: 2)
            _ = await a.reconcile([n1], epoch: 1)
            _ = await b.reconcile([n1, m], epoch: 2)

            let back = await a.reconcile([n1, m], epoch: 3)
            #expect(back.networks?.map(\.status) == [.active, .active])
            #expect(try await northbound.storedEpoch() == 3)

            let stale = await b.reconcile([n1], epoch: 2)
            #expect(stale.networks?.first?.failureClassification == .blocked)
            let mTopology = NetworkReconciler.plan(networks: [m]).expectedTopology
            #expect(try await northbound.topology().contains(mTopology))
        }
    }

    /// A failed handover is visible and writes nothing, and the next pass
    /// completes it: the successor cannot claim while the database is down,
    /// reports its networks failed, and converges once it is back.
    @Test("A handover that cannot claim the database writes nothing and completes on retry")
    func failedClaimIsVisibleAndRetried() async throws {
        try await withNorthbound { northbound in
            let b = try await northbound.agent()
            let n1 = network(UUID(), key: "n1", octet: 1)

            try northbound.stop()
            let failed = await b.reconcile([n1], epoch: 2)
            let observed = try #require(failed.networks?.first)
            #expect(observed.status == .error)
            #expect(observed.failureClassification == .transient)
            #expect(observed.lastError.contains("Could not claim network controller epoch 2"))

            try northbound.start()
            let converged = try await eventually {
                let outcome = await b.reconcile([n1], epoch: 2)
                return outcome.networks?.first?.status == .active ? outcome : nil
            }
            #expect(converged.networks?.first?.observedGeneration == 1)
            #expect(try await northbound.storedEpoch() == 2)
        }
    }

    /// The NB epoch is not authenticated, so an agent with NB write access can
    /// forge one no controller will ever be issued, and the real controller
    /// stays blocked after the forger is gone. The documented recovery
    /// ("Recovering a stuck epoch" in docs/architecture/networking.md) sets the
    /// key back to the site's current epoch with `ovn-nbctl`: that readmits the
    /// controller, which repairs the damage, and still fences out every earlier
    /// controller.
    @Test(
        "A forged epoch blocks the controller until it is reset to the site's epoch",
        .enabled(if: RealNorthbound.hasNbctl, "ovn-nbctl is not installed"))
    func forgedEpochRecoversAfterReset() async throws {
        try await withNorthbound { northbound in
            let (a, b) = (try await northbound.agent(), try await northbound.agent())
            let n1 = network(UUID(), key: "n1", octet: 1)
            let m = network(UUID(), key: "m", octet: 2)
            _ = await a.reconcile([n1], epoch: 2)
            _ = await b.reconcile([n1, m], epoch: 3)
            let mTopology = NetworkReconciler.plan(networks: [m]).expectedTopology
            let mRouter = try #require(mTopology.routerNames.first)

            // The forger claims the largest possible epoch and deletes M's router.
            try northbound.nbctl(["set", "NB_Global", ".", "\(Self.epochColumn)=\(UInt64.max)"])
            try northbound.nbctl(["lr-del", mRouter])

            let blocked = await b.reconcile([n1, m], epoch: 3)
            let failure = try #require(blocked.networks?.first)
            #expect(failure.failureClassification == .blocked)
            #expect(failure.lastError.contains("epoch \(UInt64.max) > 3"))
            #expect(failure.lastError.contains("Recovering a stuck epoch"))
            #expect(!(try await northbound.topology().contains(mTopology)))

            try northbound.nbctl(["set", "NB_Global", ".", "\(Self.epochColumn)=3"])
            let stale = await a.reconcile([n1], epoch: 2)
            #expect(stale.networks?.first?.failureClassification == .blocked)

            let repaired = await b.reconcile([n1, m], epoch: 3)
            #expect(repaired.networks?.map(\.status) == [.active, .active])
            #expect(try await northbound.topology().contains(mTopology))
            #expect(try await northbound.storedEpoch() == 3)
        }
    }

    /// The runbook's `ovn-nbctl` spelling of the epoch key: quoted, because
    /// the key itself contains a colon.
    private static let epochColumn = "external_ids:\"\(NetworkServiceLinux.topologyEpochKey)\""

    @Test("A control plane that sends no epoch gets the unfenced behavior")
    func noEpochWritesUnfenced() async throws {
        try await withNorthbound { northbound in
            let a = try await northbound.agent()
            let outcome = await a.reconcile([network(UUID(), key: "n1", octet: 1)], epoch: nil)
            #expect(outcome.networks?.first?.status == .active)
            #expect(try await northbound.storedEpoch() == nil)
        }
    }

    /// DHCP_Options rows are network-wide, so a workload attach that was in
    /// flight on the old controller across a handover must not rewrite them
    /// from its older config: here the old config has DHCP off, which would
    /// delete the successor's rows and unbind every port on the network.
    @Test("A superseded controller's workload attach cannot remove the successor's DHCP")
    func supersededWorkloadAttachCannotRemoveDHCP() async throws {
        try await withNorthbound { northbound in
            let (a, b) = (try await northbound.agent(), try await northbound.agent())
            let n1 = network(UUID(), key: "n1", octet: 1)
            _ = await a.reconcile([n1], epoch: 2)
            _ = await b.reconcile([n1], epoch: 3)

            func config(dhcp: Bool) throws -> VMNetworkConfig {
                VMNetworkConfig(
                    networkName: n1.name, networkId: n1.networkUUID,
                    macAddress: try #require(MACAddress("02:00:00:00:01:10")), ipAddress: "10.1.0.10",
                    subnet: n1.subnet, gateway: n1.gateway, dhcpEnabled: dhcp)
            }
            let dhcp = try await b.withTopologyFence(3) { try await b.resolveDHCPOptions(for: config(dhcp: true)) }
            #expect(dhcp.v4 != nil)

            // A still holds its epoch-2 tenure and an attach with DHCP off.
            await #expect(throws: OVNManagerError.self) {
                try await a.createVMNetwork(
                    vmId: "vm-1", nicIndex: 0, config: try config(dhcp: false), placement: .hostNamespace)
            }
            let rows = try await northbound.manager().getDHCPOptions()
            #expect(rows.map(\.uuid) == [dhcp.v4])
        }
    }

    // MARK: - Per-host ownership

    /// Port-group membership is this host's own state, owned per VM port
    /// rather than by the controller, so a controller that has been fenced
    /// out of topology still converges its own ports' membership.
    @Test("Port memberships stay outside the fence")
    func membershipsAreNotFenced() async throws {
        try await withNorthbound { northbound in
            let (a, b) = (try await northbound.agent(), try await northbound.agent())
            let n1 = network(UUID(), key: "n1", octet: 1)
            _ = await b.reconcile([n1], epoch: 2)

            // A VM port on N1 and the drop port group every managed port joins,
            // as the controller realizes it (managed, with its ACLs stamped).
            let observer = try await northbound.manager()
            _ = try await observer.createPortGroup(
                OVNPortGroup(
                    name: OVNNaming.dropPortGroupName,
                    external_ids: ["strato-managed": "true", NetworkServiceLinux.generationKey: "1"]))
            _ = try await observer.createLogicalSwitchPort(
                OVNLogicalSwitchPort(name: "vm-port"), onSwitch: OVNNaming.switchName(networkId: n1.networkUUID))

            let membership = DesiredPortMembership(interfaceId: UUID(), portName: "vm-port", securityGroupIds: [])
            let outcome = await a.reconcile([n1], epoch: 1, memberships: [membership])

            #expect(outcome.networks?.first?.failureClassification == .blocked)
            #expect(outcome.portMemberships?.map(\.status) == [.active])
            let groups = try await observer.getPortGroups().filter { $0.name == OVNNaming.dropPortGroupName }
            #expect(groups.first?.ports?.count == 1)
            try await observer.disconnect()
        }
    }

    // MARK: - Harness

    private func withNorthbound(_ body: (RealNorthbound) async throws -> Void) async throws {
        let northbound = try RealNorthbound(group: group)
        do {
            try northbound.start()
            try await body(northbound)
        } catch {
            await northbound.shutDown()
            throw error
        }
        await northbound.shutDown()
    }

    private func eventually<T>(
        _ attempt: () async throws -> T?, timeout: Duration = .seconds(10)
    ) async throws -> T {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let value = try await attempt() { return value }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw RealNorthbound.Failure("condition not met within \(timeout)")
    }
}

extension DesiredNetworkState {
    fileprivate var networkUUID: UUID { UUID(uuidString: networkID)! }
}

extension NetworkServiceLinux {
    fileprivate func attachNorthbound(_ manager: OVNManager) {
        ovnManager = manager
        isConnected = true
    }

    /// One desired-state pass as this site's controller at `epoch`.
    fileprivate func reconcile(
        _ networks: [DesiredNetworkState], epoch: UInt64?, memberships: [DesiredPortMembership] = []
    ) async -> NetworkReconcileOutcome {
        await reconcileNetworks(
            networks, authoritative: true, networkControllerEpoch: epoch,
            securityGroups: nil, portMemberships: memberships,
            metadataNetworks: nil, resolverNetworks: nil, dnsZones: nil)
    }
}

extension ObservedNetworkTopology {
    /// Whether every router, router port and switch-side router port of
    /// `other` is present here.
    fileprivate func contains(_ other: ObservedNetworkTopology) -> Bool {
        other.routerNames.isSubset(of: routerNames)
            && other.routerPortNames.isSubset(of: routerPortNames)
            && other.switchRouterPortNames.isSubset(of: switchRouterPortNames)
    }

    fileprivate func isDisjoint(with other: ObservedNetworkTopology) -> Bool {
        routerNames.isDisjoint(with: other.routerNames)
            && routerPortNames.isDisjoint(with: other.routerPortNames)
            && switchRouterPortNames.isDisjoint(with: other.switchRouterPortNames)
    }
}

/// A throwaway `ovsdb-server` serving an empty OVN northbound database on a
/// unix socket, plus the agents and managers connected to it. Everything it
/// started is stopped by `shutDown()`, including the managers: a client left
/// connected keeps its reconnect supervisor running after the test.
final class RealNorthbound: @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static let server = ProcessInfo.processInfo.environment["STRATO_OVSDB_SERVER"] ?? "/usr/sbin/ovsdb-server"
    static let tool = ProcessInfo.processInfo.environment["STRATO_OVSDB_TOOL"] ?? "/usr/bin/ovsdb-tool"
    static let schema =
        ProcessInfo.processInfo.environment["STRATO_OVN_NB_SCHEMA"] ?? "/usr/share/ovn/ovn-nb.ovsschema"

    static let nbctlPath = ProcessInfo.processInfo.environment["STRATO_OVN_NBCTL"] ?? "/usr/bin/ovn-nbctl"

    static var isAvailable: Bool {
        [server, tool, schema].allSatisfy { FileManager.default.fileExists(atPath: $0) }
    }

    static var hasNbctl: Bool { FileManager.default.isExecutableFile(atPath: nbctlPath) }

    private let group: MultiThreadedEventLoopGroup
    private let directory: URL
    private var process: Process?
    private var managers: [OVNManager] = []

    var socketPath: String { directory.appendingPathComponent("nb.sock").path }
    private var databasePath: String { directory.appendingPathComponent("nb.db").path }

    init(group: MultiThreadedEventLoopGroup) throws {
        self.group = group
        // Short: unix socket paths are limited to 107 bytes.
        directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("nb-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.run(Self.tool, ["create", databasePath, Self.schema])
    }

    /// Starts (or restarts) the server on the same database and socket.
    func start() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.server)
        process.arguments = [
            "--remote=punix:\(socketPath)",
            "--unixctl=\(directory.appendingPathComponent("ctl").path)",
            "--log-file=\(directory.appendingPathComponent("log").path)",
            "-vfile:info", "-vconsole:off",
            databasePath,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: socketPath) {
            guard Date() < deadline, process.isRunning else { throw Failure("ovsdb-server did not start") }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    func stop() throws {
        guard let process else { return }
        self.process = nil
        // SIGKILL, not `terminate()`: the server inherits the test runner's
        // signal mask, which can leave SIGTERM pending. Its database is a
        // journal, so a restart on the same file loses nothing committed.
        kill(process.processIdentifier, SIGKILL)
        Self.waitForExit(process, timeout: 5)
        try? FileManager.default.removeItem(atPath: socketPath)
    }

    /// Reaps `process` directly instead of `waitUntilExit()`, which spins a
    /// run loop that nothing wakes on a Swift Testing worker thread. Returns
    /// whether it exited, with its status if this call reaped it.
    @discardableResult
    private static func waitForExit(_ process: Process, timeout: TimeInterval) -> Bool {
        waitForExitStatus(process, timeout: timeout) != nil
    }

    private static func waitForExitStatus(_ process: Process, timeout: TimeInterval) -> Int32? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            var status: Int32 = 0
            let reaped = waitpid(process.processIdentifier, &status, WNOHANG)
            if reaped == process.processIdentifier { return (status >> 8) & 0xff }
            // Already reaped by Foundation's own child handling.
            if reaped == -1 && errno == ECHILD { return process.terminationStatus }
            Thread.sleep(forTimeInterval: 0.01)
        } while Date() < deadline
        return nil
    }

    func manager() async throws -> OVNManager {
        let manager = OVNManager(
            endpoint: .unix(path: socketPath),
            reconnect: OVSDBReconnectPolicy(initialBackoff: .milliseconds(20), maximumBackoff: .milliseconds(100)),
            eventLoopGroup: group)
        try await manager.connect()
        managers.append(manager)
        return manager
    }

    /// An agent's network service with its own northbound connection.
    func agent() async throws -> NetworkServiceLinux {
        let service = NetworkServiceLinux(logger: Logger(label: "agent"))
        await service.attachNorthbound(try await manager())
        return service
    }

    /// The Strato-managed topology currently in the database.
    func topology() async throws -> ObservedNetworkTopology {
        let observer = NetworkServiceLinux(logger: Logger(label: "observer"))
        await observer.attachNorthbound(try await manager())
        return try await observer.observeTopology()
    }

    /// Runs `ovn-nbctl` against this database, as an operator (or a rogue
    /// writer) would.
    func nbctl(_ arguments: [String]) throws {
        try Self.run(Self.nbctlPath, ["--db=unix:\(socketPath)", "--no-leader-only"] + arguments)
    }

    func storedEpoch() async throws -> UInt64? {
        try await manager().writerEpoch(key: NetworkServiceLinux.topologyEpochKey)
    }

    func shutDown() async {
        for manager in managers { try? await manager.disconnect() }
        managers.removeAll()
        try? stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let status = waitForExitStatus(process, timeout: 30)
        guard status == 0 else {
            let command = ([executable] + arguments).joined(separator: " ")
            throw Failure("\(command) exited \(status.map(String.init) ?? "late")")
        }
    }
}
#endif
