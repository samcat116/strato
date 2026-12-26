import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Hosts, disks and projects of a managed Ceph cluster")
struct CephClusterConfiguratorTests {
    private let host = FakeCephHost()
    private let clock = ManualClock()
    private let clusterID = UUID()
    private let fsid = UUID()
    private var ceph: FakeCeph { host.ceph }
    /// A key for AES-128, which starts with its type.
    private static let key = Data([1, 0] + [UInt8](repeating: 7, count: 26)).base64EncodedString()

    private var reconciler: CephClusterReconciler {
        host.clusters = [fsid.uuidString.lowercased()]
        return CephClusterReconciler(host: host, now: { [clock] in clock.now }, logger: Logger(label: "test"))
    }

    private func node(_ number: Int, monitor: Bool = true, disks: Int = 1) -> DesiredCephHost {
        DesiredCephHost(
            hostname: "node-\(number)", address: "10.0.0.\(number)", network: "10.0.0.0/24", runsMonitor: monitor,
            devicePaths: (0..<disks).map { "/dev/disk/by-id/wwn-\(number)\($0)" })
    }

    /// Lets the reconciler look twice: what the first pass starts, the second one
    /// finds running.
    private func apply(
        generation: Int64 = 1, hosts: [DesiredCephHost], pool: Bool = true, copies: Int64 = 3,
        clients: [DesiredCephClient] = [], to reconciler: CephClusterReconciler
    ) async throws -> ObservedCephCluster {
        let desired = DesiredCephCluster(
            clusterId: clusterID, fsid: fsid, generation: generation, orchestratorKey: FakeCeph.key,
            controller: DesiredCephController(
                containerImage: "ceph:v20", needsBootstrap: false, hosts: hosts,
                pool: pool ? DesiredCephPool(name: "strato", replicaCount: copies) : nil, clients: clients))
        for _ in 1...2 {
            await reconciler.apply(desired)
            await reconciler.settle()
        }
        return try #require(await reconciler.observed)
    }

    private let project = DesiredCephClient(name: "client.strato-p1", namespace: "p1", key: Self.key)

    @Test("Three hosts with disks become a cluster that a project can use")
    func wholeCluster() async throws {
        let observed = try await apply(hosts: [node(1), node(2), node(3)], clients: [project], to: reconciler)

        #expect(
            ceph.changes == [
                "orch host add node-2 10.0.0.2 --labels _admin", "orch host add node-3 10.0.0.3 --labels _admin",
                "mon on node-1,node-2,node-3", "osd on node-1", "osd on node-2", "osd on node-3",
                "osd pool create strato --bulk --size 3", "pool init strato",
                "mon set auth_allowed_ciphers aes,aes256k", "health mute AUTH_INSECURE_KEYS_ALLOWED --sticky",
                "health mute AUTH_INSECURE_KEYS_CREATABLE --sticky",
                "health mute AUTH_INSECURE_CLIENT_KEY_TYPE --sticky",
                "namespace create --pool strato --namespace p1", "auth import -i /mnt/input",
            ])
        #expect(ceph.disks["node-2"] == ["/dev/disk/by-id/wwn-20"])
        #expect(ceph.identities["client.strato-p1"]?.key == Self.key)
        #expect(
            ceph.identities["client.strato-p1"]?.caps == [
                "mon": "profile rbd", "mgr": "profile rbd pool=strato namespace=p1",
                "osd": "profile rbd pool=strato namespace=p1",
            ])
        #expect(observed.optionalLastError == nil)
        #expect(observed.optionalPhase == nil)
        #expect(observed.observedGeneration == 1)
        #expect(observed.controller.hosts.values.map(\.isEnrolled) == [true, true, true])
        #expect(observed.controller.osds.values.map(\.hostname) == ["node-1", "node-2", "node-3"])
        #expect(observed.controller.pool == ObservedCephPool(name: "strato", storedBytes: 5, availableBytes: 90))
        #expect(observed.controller.clients.values == ["client.strato-p1"])
    }

    @Test("A cluster that is as wanted isn't touched, also after the agent starts again")
    func steadyState() async throws {
        let hosts = [node(1), node(2), node(3)]
        _ = try await apply(hosts: hosts, clients: [project], to: reconciler)
        ceph.changes = []
        let observed = try await apply(hosts: hosts, clients: [project], to: reconciler)
        #expect(ceph.changes.isEmpty)
        #expect(observed.observedGeneration == 1)
    }

    @Test("Something changed by hand is put right after a while")
    func drift() async throws {
        let reconciler = reconciler
        let hosts = [node(1), node(2), node(3)]
        _ = try await apply(hosts: hosts, to: reconciler)
        ceph.monitors = ["node-1"]
        clock.advance(by: .seconds(31))
        _ = try await apply(hosts: hosts, to: reconciler)
        #expect(ceph.monitors == ["node-1"])
        clock.advance(by: .seconds(600))
        _ = try await apply(hosts: hosts, to: reconciler)
        #expect(ceph.monitors.count == 3)
    }

    @Test("A host that can't be reached is named, and holds up nothing but the monitors")
    func unreachableHost() async throws {
        ceph.unreachable = ["node-3"]
        let reconciler = reconciler
        let observed = try await apply(hosts: [node(1), node(2), node(3)], to: reconciler)
        #expect(
            observed.lastError == "node-3 couldn't join: ceph orch host add failed: can't log in")
        #expect(observed.observedGeneration == 0)
        #expect(observed.controller.hosts.values.last?.isEnrolled == false)
        #expect(observed.controller.hosts.values.last?.issue == "ceph orch host add failed: can't log in")
        #expect(observed.controller.hasStatus)
        // Two of them would both have to run.
        #expect(ceph.monitors == ["node-1"])
        #expect(ceph.disks.count == 2)
        #expect(ceph.pools.isEmpty)

        ceph.unreachable = []
        let later = try await apply(hosts: [node(1), node(2), node(3)], to: reconciler)
        #expect(later.optionalLastError == nil)
        #expect(later.observedGeneration == 1)
        #expect(ceph.monitors.count == 3)
    }

    @Test("While disks are being prepared, the change isn't done and the pool waits")
    func slowDisks() async throws {
        ceph.slow = ["node-2"]
        let reconciler = reconciler
        let observed = try await apply(hosts: [node(1), node(2), node(3)], clients: [project], to: reconciler)
        #expect(observed.phase == "preparing disks on node-2")
        #expect(observed.observedGeneration == 0)
        #expect(ceph.pools.isEmpty)
        #expect(ceph.identities["client.strato-p1"] == nil)

        ceph.slow = []
        let later = try await apply(hosts: [node(1), node(2), node(3)], clients: [project], to: reconciler)
        #expect(later.optionalPhase == nil)
        #expect(later.observedGeneration == 1)
        #expect(ceph.identities["client.strato-p1"] != nil)
    }

    @Test("Two hosts get one monitor and no pool")
    func twoHosts() async throws {
        let observed = try await apply(hosts: [node(1), node(2, monitor: false)], pool: false, to: reconciler)
        #expect(ceph.monitors == ["node-1"])
        #expect(ceph.hosts.first { $0.name == "node-2" }?.labels == [])
        #expect(ceph.pools.isEmpty)
        #expect(observed.observedGeneration == 1)
    }

    @Test("One host is enough for a single copy, and Ceph's own pool gets no more either")
    func singleCopy() async throws {
        let reconciler = reconciler
        let observed = try await apply(hosts: [node(1)], copies: 1, clients: [project], to: reconciler)
        // The default comes before the disk, with which Ceph makes its pool.
        #expect(
            ceph.changes.prefix(5) == [
                "config set global osd_pool_default_size 1", "osd on node-1", "osd pool create strato --bulk --size 1",
                "pool init strato", "health mute POOL_NO_REDUNDANCY --sticky",
            ])
        #expect(observed.optionalLastError == nil)
        #expect(observed.optionalPhase == nil)
        #expect(observed.observedGeneration == 1)
        #expect(observed.controller.clients.values == ["client.strato-p1"])

        ceph.changes = []
        clock.advance(by: .seconds(601))
        _ = try await apply(hosts: [node(1)], copies: 1, clients: [project], to: reconciler)
        #expect(ceph.changes.isEmpty)

        // An upgrade makes Ceph forget what was silenced.
        ceph.mutes.removeAll { $0 == "POOL_NO_REDUNDANCY" }
        ceph.warnings = ["POOL_NO_REDUNDANCY"]
        clock.advance(by: .seconds(31))
        _ = try await apply(hosts: [node(1)], copies: 1, clients: [project], to: reconciler)
        #expect(ceph.changes == ["health mute POOL_NO_REDUNDANCY --sticky"])
    }

    @Test("One copy becomes three once three hosts have disks, and never the other way round")
    func moreCopies() async throws {
        let reconciler = reconciler
        _ = try await apply(hosts: [node(1)], copies: 1, to: reconciler)
        ceph.pools[".mgr"] = true
        ceph.sizes[".mgr"] = 1
        ceph.slow = ["node-3"]
        let hosts = [node(1), node(2), node(3)]
        var observed = try await apply(generation: 2, hosts: hosts, copies: 3, clients: [project], to: reconciler)
        #expect(observed.phase == "waiting for disks on 3 hosts")
        #expect(observed.observedGeneration == 1)
        #expect(ceph.sizes == ["strato": 1, ".mgr": 1])
        #expect(ceph.mutes.contains("POOL_NO_REDUNDANCY"))
        // Projects needn't wait for it.
        #expect(observed.controller.clients.values == ["client.strato-p1"])

        // One at a time. With one of three, Ceph would take no writes meanwhile. It
        // calls the groups clean until it has noticed.
        ceph.slow = []
        ceph.copies = 1
        for state in ["active+clean", "active+undersized+degraded", "active+clean"] {
            ceph.groupState = state
            observed = try await apply(generation: 2, hosts: hosts, copies: 3, clients: [project], to: reconciler)
            #expect(observed.phase == "making 3 copies of everything")
            #expect(observed.observedGeneration == 1)
            #expect(ceph.sizes == ["strato": 2, ".mgr": 2])
        }
        for copies in [2, 2] {
            ceph.copies = copies
            observed = try await apply(generation: 2, hosts: hosts, copies: 3, clients: [project], to: reconciler)
            #expect(observed.phase == "making 3 copies of everything")
            #expect(ceph.sizes == ["strato": 3, ".mgr": 3])
        }
        ceph.copies = 3
        observed = try await apply(generation: 2, hosts: hosts, copies: 3, clients: [project], to: reconciler)
        #expect(observed.optionalPhase == nil)
        #expect(observed.observedGeneration == 2)
        #expect(ceph.sizes == ["strato": 3, ".mgr": 3])
        #expect(ceph.defaultSize == 3)
        #expect(!ceph.mutes.contains("POOL_NO_REDUNDANCY"))

        // Copies that are lost later hold nothing up.
        ceph.copies = 2
        observed = try await apply(generation: 3, hosts: hosts, copies: 3, to: reconciler)
        #expect(observed.observedGeneration == 3)

        _ = try await apply(generation: 4, hosts: hosts, copies: 1, clients: [project], to: reconciler)
        #expect(ceph.sizes == ["strato": 3, ".mgr": 3])
    }

    @Test("Only Strato's own identities are taken away, and a changed key is replaced")
    func identities() async throws {
        let reconciler = reconciler
        let hosts = [node(1), node(2), node(3)]
        _ = try await apply(hosts: hosts, clients: [project], to: reconciler)
        ceph.identities["client.backup"] = ("k", [:])
        ceph.identities["client.strato-p1"]?.key = "other"
        _ = try await apply(generation: 2, hosts: hosts, clients: [project], to: reconciler)
        #expect(ceph.identities["client.strato-p1"]?.key == Self.key)
        #expect(ceph.namespaces == ["p1"])
        // Until the pool is there, an identity that is to go stays, and is reported.
        ceph.pools = [:]
        ceph.slow = ["node-1", "node-2", "node-3"]
        ceph.osds = []
        var observed = try await apply(generation: 3, hosts: hosts, to: reconciler)
        #expect(observed.controller.clients.values == ["client.strato-p1"])
        ceph.slow = []
        observed = try await apply(generation: 4, hosts: hosts, to: reconciler)
        #expect(observed.controller.clients.values.isEmpty)
        #expect(ceph.identities.keys.sorted() == ["client.admin", "client.backup"])
        #expect(ceph.namespaces == ["p1"])
    }

    @Test("Hosts and disks that aren't wanted anymore stay, and Ceph claims no more there")
    func removal() async throws {
        let reconciler = reconciler
        _ = try await apply(hosts: [node(1), node(2), node(3), node(4, monitor: false)], to: reconciler)
        ceph.changes = []
        _ = try await apply(generation: 2, hosts: [node(1), node(2), node(3, disks: 0)], to: reconciler)
        #expect(ceph.changes == ["orch set-unmanaged osd.strato-node-3"])
        #expect(ceph.hosts.count == 4)
    }

    @Test("Without a manager the cluster is reported and left alone")
    func noManager() async throws {
        let reconciler = reconciler
        _ = try await apply(hosts: [node(1)], pool: false, to: reconciler)
        ceph.hasManager = false
        ceph.changes = []
        // In an upgrade another one takes over within seconds.
        var observed = try await apply(generation: 2, hosts: [node(1), node(2)], pool: false, to: reconciler)
        #expect(observed.phase == "waiting for Ceph's manager")
        #expect(observed.lastError.isEmpty)
        clock.advance(by: CephClusterReconciler.managerGrace)
        observed = try await apply(generation: 2, hosts: [node(1), node(2)], pool: false, to: reconciler)
        #expect(observed.lastError.contains("no active manager"))
        #expect(observed.controller.orchestratorKey == FakeCeph.key)
        #expect(observed.controller.osds.values.count == 1)
        #expect(ceph.changes.isEmpty)

        ceph.hasManager = true
        observed = try await apply(generation: 2, hosts: [node(1), node(2)], pool: false, to: reconciler)
        #expect(observed.lastError.isEmpty)
        #expect(!ceph.changes.isEmpty)
    }

    @Test("Without a manager long after the last change, the cluster is reported too")
    func losingManager() async throws {
        let reconciler = reconciler
        _ = try await apply(hosts: [node(1)], pool: false, to: reconciler)
        ceph.hasManager = false
        for _ in 1...3 {
            clock.advance(by: CephClusterReconciler.statusInterval)
            _ = try await apply(hosts: [node(1)], pool: false, to: reconciler)
        }
        #expect(await reconciler.observed?.lastError.contains("no active manager") == true)
    }

    @Test("Warnings that an upgrade brought back are silenced at the next look")
    func silencingAgain() async throws {
        let reconciler = reconciler
        let hosts = (1...3).map { node($0) }
        _ = try await apply(hosts: hosts, clients: [project], to: reconciler)
        (ceph.changes, ceph.mutes, ceph.warnings) = ([], [], ["AUTH_INSECURE_KEYS_ALLOWED"])
        clock.advance(by: CephClusterReconciler.statusInterval)
        _ = try await apply(hosts: hosts, clients: [project], to: reconciler)
        #expect(ceph.changes.first == "health mute AUTH_INSECURE_KEYS_ALLOWED --sticky")
    }

    @Test("Monitors may be in the networks of all hosts")
    func networks() async throws {
        var other = node(2)
        other.address = "10.0.7.2"
        other.network = "10.0.7.0/24"
        _ = try await apply(hosts: [node(1), other, node(3)], pool: false, to: reconciler)
        #expect(ceph.networks == "10.0.0.0/24,10.0.7.0/24")
    }
}
