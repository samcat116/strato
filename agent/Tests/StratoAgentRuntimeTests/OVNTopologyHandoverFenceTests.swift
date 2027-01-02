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
            #expect(await a.admitTopologyWriter(.init(epoch: 1)) == .fenced(epoch: 1))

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

            await northbound.stop()
            let failed = await b.reconcile([n1], epoch: 2)
            let observed = try #require(failed.networks?.first)
            #expect(observed.status == .error)
            #expect(observed.failureClassification == .transient)
            #expect(observed.lastError.contains("Could not claim network controller epoch 2"))

            try await northbound.start()
            let converged = try await eventually {
                let outcome = await b.reconcile([n1], epoch: 2)
                return outcome.networks?.first?.status == .active ? outcome : nil
            }
            #expect(converged.networks?.first?.observedGeneration == 1)
            #expect(try await northbound.storedEpoch() == 2)
        }
    }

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

    // MARK: - Another site's database

    /// A host is moved from site A to site B while its configuration still
    /// names A's database, and becomes B's first controller. Epochs come from
    /// one sequence for all sites, so B's is larger than A's.
    @Test("A host moved to another site leaves its old site's database alone")
    func movedHostLeavesOldSiteAlone() async throws {
        try await withNorthbound { northbound in
            let (a, moved) = (try await northbound.agent(), try await northbound.agent())
            let (siteA, siteB) = (UUID(), UUID())
            let old = network(UUID(), key: "old", octet: 1)
            let new = network(UUID(), key: "new", octet: 2)
            _ = await a.reconcile([old], epoch: 1, site: siteA)
            #expect(await moved.networkDatabaseSite() == siteA)
            let before = try await northbound.topology()

            // With and without networks of its own: an empty list tears down too.
            _ = await moved.reconcile([], epoch: 2, site: siteB)
            let refused = await moved.reconcile([new], epoch: 2, site: siteB)
            let observed = try #require(refused.networks?.first)
            #expect(observed.failureClassification == .blocked)
            #expect(observed.lastError.contains(siteA.uuidString) && observed.lastError.contains("ovn_northbound"))
            #expect(try await northbound.topology() == before)
            #expect(try await northbound.storedEpoch() == 1)

            // A's controller still has its database.
            let extended = await a.reconcile([old, network(UUID(), key: "x", octet: 3)], epoch: 1, site: siteA)
            #expect(extended.networks?.map(\.status) == [.active, .active])
        }
    }

    /// The control plane says that nobody is left at site A, so the database
    /// came along with its only host.
    @Test("A site's only host takes its own database to another site")
    func onlyHostKeepsItsDatabase() async throws {
        try await withNorthbound { northbound in
            let host = try await northbound.agent()
            let (siteA, siteB) = (UUID(), UUID())
            let old = network(UUID(), key: "old", octet: 1)
            let new = network(UUID(), key: "new", octet: 2)
            _ = await host.reconcile([old], epoch: 1, site: siteA)

            let refused = await host.reconcile([new], epoch: 2, site: siteB, vacated: UUID())
            #expect(refused.networks?.first?.failureClassification == .blocked)

            let moved = await host.reconcile([new], epoch: 2, site: siteB, vacated: siteA)
            #expect(moved.networks?.map(\.status) == [.active])
            #expect(await host.networkDatabaseSite() == siteB)
            let topology = try await northbound.topology()
            #expect(topology.contains(NetworkReconciler.plan(networks: [new]).expectedTopology))
            #expect(topology.isDisjoint(with: NetworkReconciler.plan(networks: [old]).expectedTopology))
        }
    }

    /// The sync that said nobody is left at site A can be older than a host
    /// that joined A since and took the database over.
    @Test("A vacated site's database isn't taken from a newer controller")
    func newerControllerKeepsVacatedDatabase() async throws {
        try await withNorthbound { northbound in
            let (moved, joined) = (try await northbound.agent(), try await northbound.agent())
            let (siteA, siteB) = (UUID(), UUID())
            _ = await joined.reconcile([network(UUID(), key: "a", octet: 1)], epoch: 3, site: siteA)
            let before = try await northbound.topology()

            let refused = await moved.reconcile(
                [network(UUID(), key: "b", octet: 2)], epoch: 2, site: siteB, vacated: siteA)
            #expect(refused.networks?.first?.failureClassification == .blocked)
            #expect(await moved.networkDatabaseSite() == siteA)
            #expect(try await northbound.topology() == before)
        }
    }

    @Test("A controller records its site in a database that an older agent has claimed")
    func olderDatabaseGetsItsSite() async throws {
        try await withNorthbound { northbound in
            let (a, b) = (try await northbound.agent(), try await northbound.agent())
            let site = UUID()
            let n1 = network(UUID(), key: "n1", octet: 1)
            try await northbound.transact(
                #"{"op":"insert","table":"NB_Global","row":{"external_ids":["map",[["operator","kept"]]]}}"#)
            _ = await a.reconcile([n1], epoch: 1)
            #expect(await a.networkDatabaseSite() == nil)

            // The same tenure, once the agent and the control plane know sites.
            #expect(await a.reconcile([n1], epoch: 1, site: site).networks?.map(\.status) == [.active])
            #expect(await a.networkDatabaseSite() == site)

            // A handover inside the site is as before, also from a control plane
            // that doesn't name the site.
            #expect(await b.reconcile([n1], epoch: 2, site: site).networks?.map(\.status) == [.active])
            #expect(await a.reconcile([n1], epoch: 3).networks?.map(\.status) == [.active])
            #expect(await a.networkDatabaseSite() == site)
            let global = try #require(try await northbound.manager().getNBGlobal())
            #expect(global.external_ids?["operator"] == "kept")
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
                    external_ids: [
                        "strato-managed": "true",
                        NetworkServiceLinux.generationKey: String(SecurityGroupACLBuilder.dropGroupRevision),
                        NetworkServiceLinux.builderRevisionKey: String(SecurityGroupACLBuilder.aclSchemaRevision),
                    ]))
            let membership = DesiredPortMembership(interfaceId: UUID(), portName: "vm-port", securityGroupIds: [])
            let before = await a.reconcile([n1], epoch: 1, memberships: [membership])
            #expect(before.portMemberships?.first?.optionalFailureClassification == .blocked)
            #expect(before.portMemberships?.first?.hasLastError == false)

            let portID = try await observer.createLogicalSwitchPort(
                OVNLogicalSwitchPort(name: "vm-port"), onSwitch: OVNNaming.switchName(networkId: n1.networkUUID))

            // A stamp without the mandatory deny ACLs is not sufficient.
            await #expect(throws: ConvergenceError.self) {
                try await a.joinSecurityGroups(
                    portName: "vm-port", portUUID: portID, groupIds: [], metadataDenied: false)
            }
            let unready = await a.reconcile([n1], epoch: 1, memberships: [membership])
            #expect(unready.portMemberships?.first?.status == .error)
            let drop = try #require(
                SecurityGroupReconciler.plan(securityGroups: []).plans.first { $0.name == OVNNaming.dropPortGroupName })
            #expect(try await b.ensurePortGroup(drop))
            let repaired = try await observer.getPortGroup(named: drop.name)
            #expect(repaired?.acls?.count == drop.acls.count)

            let outcome = await a.reconcile([n1], epoch: 1, memberships: [membership])

            #expect(outcome.networks?.first?.failureClassification == .blocked)
            #expect(outcome.portMemberships?.map(\.status) == [.active])
            let groups = try await observer.getPortGroups().filter { $0.name == OVNNaming.dropPortGroupName }
            #expect(groups.first?.ports?.count == 1)
            try await observer.disconnect()
        }
    }

    /// The site's network controller writes the ACLs, maybe in another release.
    @Test("Ports join groups whose ACLs another release wrote, if the drops are there", arguments: [-1, 1] as [Int64])
    func membershipAcrossReleases(skew: Int64) async throws {
        func row(_ direction: String, _ action: String) throws -> OVNACL {
            let json: [String: Any] = [
                "_uuid": UUID().uuidString, "priority": 1, "direction": direction, "match": "ip", "action": action,
            ]
            return try JSONDecoder().decode(OVNACL.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let generation = SecurityGroupACLBuilder.dropGroupRevision
        let builder = SecurityGroupACLBuilder.aclSchemaRevision
        func accepts(
            generation: Int64, builder: Int64?, _ rules: [(direction: String, action: String)],
            name: String = OVNNaming.dropPortGroupName
        ) async throws -> Bool {
            let rows = try rules.map { try row($0.direction, $0.action) }
            // Another group's drops must not count.
            let foreign = try ["from-lport", "to-lport"].map { try row($0, "drop") }
            var ids = ["strato-managed": "true", NetworkServiceLinux.generationKey: String(generation)]
            ids[NetworkServiceLinux.builderRevisionKey] = builder.map { String($0) }
            let group = OVNPortGroup(name: name, acls: rows.compactMap(\.uuid), external_ids: ids)
            return await NetworkServiceLinux.hasMembershipACLs(group) { foreign + rows }
        }
        let drops = [("from-lport", "drop"), ("to-lport", "drop")]
        #expect(try await accepts(generation: generation + skew, builder: builder, drops))
        #expect(try await accepts(generation: generation, builder: builder + skew, drops))
        #expect(try await !accepts(generation: generation + skew, builder: builder, []))
        #expect(try await !accepts(generation: generation + skew, builder: nil, drops))
        // This release's own revision needs all its rules.
        #expect(try await !accepts(generation: generation, builder: builder, drops))
        // Only an allow is left, or the drop of one direction.
        #expect(try await !accepts(generation: generation + skew, builder: builder, [("to-lport", "allow")]))
        #expect(try await !accepts(generation: generation + skew, builder: builder, [drops[0], ("to-lport", "allow")]))

        let metadata = OVNNaming.metadataDenyPortGroupName
        #expect(try await accepts(generation: 99, builder: builder, [drops[0], drops[0]], name: metadata))
        #expect(try await !accepts(generation: 99, builder: builder, [drops[0]], name: metadata))
        // A tenant group may have no rules.
        #expect(try await accepts(generation: 1, builder: builder + skew, [], name: "sg"))
    }

    // MARK: - Harness

    private func withNorthbound(_ body: (RealNorthbound) async throws -> Void) async throws {
        try await RealNorthbound.withServer(on: group, body)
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
        _ networks: [DesiredNetworkState], epoch: UInt64?, site: UUID? = nil, vacated: UUID? = nil,
        memberships: [DesiredPortMembership] = []
    ) async -> NetworkReconcileOutcome {
        await reconcileNetworks(
            networks, authoritative: true,
            networkController: epoch.map { .init(epoch: $0, siteID: site, vacatedSiteID: vacated) },
            securityGroups: nil, portMemberships: memberships,
            metadataNetworks: nil, resolverNetworks: nil, dnsZones: nil, siteUplink: nil)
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

    static var isAvailable: Bool {
        [server, tool, schema].allSatisfy { FileManager.default.fileExists(atPath: $0) }
    }

    private let group: MultiThreadedEventLoopGroup
    private let directory: URL
    private var process: Process?
    private var managers: [OVNManager] = []

    var socketPath: String { directory.appendingPathComponent("nb.sock").path }
    var logPath: String { directory.appendingPathComponent("log").path }
    private var databasePath: String { directory.appendingPathComponent("nb.db").path }

    /// Runs `body` with a server, and stops it whether or not `body` throws.
    static func withServer(
        on group: MultiThreadedEventLoopGroup, _ body: (RealNorthbound) async throws -> Void
    ) async throws {
        let northbound = try await RealNorthbound(group: group)
        do {
            try await northbound.start()
            try await body(northbound)
        } catch {
            await northbound.shutDown()
            throw error
        }
        await northbound.shutDown()
    }

    private init(group: MultiThreadedEventLoopGroup) async throws {
        self.group = group
        // Short: unix socket paths are limited to 107 bytes.
        directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("nb-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await Self.run(Self.tool, ["create", databasePath, Self.schema])
    }

    /// The tables in which each transaction deleted rows, oldest first. The
    /// database file is a journal with one JSON object per transaction.
    func deletions() throws -> [[String: Int]] {
        try String(contentsOfFile: databasePath, encoding: .utf8).split(separator: "\n").compactMap { line in
            guard let tables = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                return nil
            }
            let deleted = tables.compactMapValues { rows in
                (rows as? [String: Any])?.values.filter { $0 is NSNull }.count
            }.filter { $0.value > 0 }
            return deleted.isEmpty ? nil : deleted
        }
    }

    /// Starts (or restarts) the server on the same database and socket.
    func start() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.server)
        process.arguments = [
            "--remote=punix:\(socketPath)",
            "--unixctl=\(directory.appendingPathComponent("ctl").path)",
            "--log-file=\(logPath)",
            "-vfile:info", "-vconsole:off",
            databasePath,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: socketPath) {
            guard ContinuousClock.now < deadline, process.isRunning else {
                throw Failure("ovsdb-server did not start")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Its database is a journal, so a restart on the same file loses nothing
    /// committed.
    func stop() async {
        guard let process else { return }
        self.process = nil
        process.killIfRunning()
        _ = await process.exits(within: .seconds(5))
        try? FileManager.default.removeItem(atPath: socketPath)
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
    func agent(
        uplink: OVNUplinkConfig? = nil, hostUplink: HostUplinkConfig? = nil,
        hasUpstreamSession: @escaping @Sendable () async -> Bool? = { nil }
    ) async throws -> NetworkServiceLinux {
        let service = NetworkServiceLinux(
            nbConnection: "unix:\(socketPath)", uplink: uplink, hostUplink: hostUplink,
            hasUpstreamSession: hasUpstreamSession,
            logger: Logger(label: "agent"))
        await service.attachNorthbound(try await manager())
        return service
    }

    /// The Strato-managed topology currently in the database.
    func topology() async throws -> ObservedNetworkTopology {
        let observer = NetworkServiceLinux(logger: Logger(label: "observer"))
        await observer.attachNorthbound(try await manager())
        return try await observer.observeTopology()
    }

    func storedEpoch() async throws -> UInt64? {
        try await manager().writerEpoch(key: NetworkServiceLinux.topologyEpochKey)
    }

    /// One raw OVSDB operation, for a row that OVN's own daemons write.
    func transact(_ operation: String) async throws {
        try await Self.run(
            "/usr/bin/ovsdb-client", ["transact", "unix:\(socketPath)", #"["OVN_Northbound",\#(operation)]"#])
    }

    /// One command for the running server.
    func control(_ command: [String]) async throws {
        try await Self.run(
            "/usr/bin/ovs-appctl", ["-t", directory.appendingPathComponent("ctl").path] + command)
    }

    private func shutDown() async {
        for manager in managers { try? await manager.disconnect() }
        managers.removeAll()
        await stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private static func run(_ executable: String, _ arguments: [String]) async throws {
        let result = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: executable), arguments: arguments, timeout: .seconds(30))
        guard result.terminationStatus == 0 else {
            let command = ([executable] + arguments).joined(separator: " ")
            throw Failure("\(command) exited \(result.terminationStatus): \(result.combinedOutput)")
        }
    }
}
#endif
