import Foundation
import Logging
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentCore

@Suite("Managed Ceph cluster on a host")
struct CephClusterReconcilerTests {
    private static let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIP ceph-cluster"
    private let host = FakeCephHost()
    private let clock = ManualClock()
    private let clusterID = UUID()
    private let fsid = UUID()

    private var reconciler: CephClusterReconciler {
        CephClusterReconciler(host: host, now: { [clock] in clock.now }, logger: Logger(label: "test"))
    }

    private func desired(
        fsid: UUID? = nil, generation: Int64 = 1, key: String? = nil, controls: Bool = false,
        needsBootstrap: Bool = true
    ) -> DesiredCephCluster {
        DesiredCephCluster(
            clusterId: clusterID, fsid: fsid ?? self.fsid, generation: generation, orchestratorKey: key,
            controller: controls
                ? DesiredCephController(containerImage: "ceph:v20", needsBootstrap: needsBootstrap) : nil)
    }

    private func apply(_ desired: DesiredCephCluster?, to reconciler: CephClusterReconciler) async
        -> ObservedCephCluster?
    {
        await reconciler.apply(desired)
        await reconciler.settle()
        return await reconciler.observed
    }

    @Test("The storage controller creates the cluster, reports it and lets the orchestrator in")
    func bootstrap() async throws {
        let observed = try #require(await apply(desired(controls: true), to: reconciler))

        #expect(host.log == ["pull ceph:v20", "bootstrap \(fsid.uuidString.lowercased()) on 10.0.0.1"])
        #expect(observed.controller.fsid == fsid.uuidString.lowercased())
        #expect(observed.controller.monEndpoints.values == ["v2:10.0.0.1:3300"])
        #expect(observed.controller.status.health == .warning)
        #expect(observed.controller.orchestratorKey == Self.key)
        #expect(observed.orchestratorKey == Self.key)
        #expect(observed.observedGeneration == 1)
        #expect(observed.optionalLastError == nil)
        #expect(observed.optionalPhase == nil)
        #expect(host.key == Self.key)
    }

    @Test("A cluster that exists is only looked at, and not more often than needed")
    func steadyState() async throws {
        let reconciler = reconciler
        _ = await apply(desired(controls: true), to: reconciler)
        let looks = host.cephCalls
        _ = await apply(desired(controls: true, needsBootstrap: false), to: reconciler)
        #expect(host.cephCalls == looks)
        clock.advance(by: .seconds(31))
        _ = await apply(desired(controls: true, needsBootstrap: false), to: reconciler)
        #expect(host.cephCalls == looks * 2)
        #expect(host.log.count == 2)
        #expect(host.record?.state == .inUse)
    }

    @Test("Other hosts let the orchestrator in once its key is known, and create nothing")
    func member() async throws {
        let reconciler = reconciler
        let waiting = try #require(await apply(desired(), to: reconciler))
        #expect(waiting.optionalOrchestratorKey == nil)
        #expect(waiting.hostname == "node-1")
        #expect(waiting.network == "10.0.0.0/24")

        let observed = try #require(await apply(desired(key: Self.key), to: reconciler))
        #expect(observed.orchestratorKey == Self.key)
        #expect(!observed.hasController)
        #expect(host.log.isEmpty)
    }

    @Test(
        "Nothing but a single plain key gets into authorized_keys",
        arguments: ["command=\"sh\" ssh-ed25519 AAAA", "ssh-ed25519 AAAA\nssh-ed25519 BBBB", "", "hello"])
    func rejectsKey(key: String) async throws {
        let observed = try #require(await apply(desired(key: key), to: reconciler))
        #expect(observed.optionalLastError == CephClusterError.invalidKey.description)
        #expect(host.key == nil)
    }

    @Test("A host that lacks something says what, and doesn't try")
    func missingPrerequisites() async throws {
        host.missing = ["cephadm is not installed"]
        let observed = try #require(await apply(desired(controls: true), to: reconciler))
        #expect(observed.lastError == "This host can't run Ceph: cephadm is not installed")
        #expect(observed.failedGeneration == 1)
        #expect(observed.observedGeneration == 0)
        #expect(host.log.isEmpty)
    }

    @Test("A failed attempt is reported at once and repeated after a while, without its remains")
    func retry() async throws {
        let reconciler = reconciler
        host.bootstrapError = .commandFailed("cephadm bootstrap failed: no space left")
        let failed = try #require(await apply(desired(controls: true), to: reconciler))
        #expect(failed.lastError == "cephadm bootstrap failed: no space left")
        #expect(host.log.count == 2)

        host.bootstrapError = nil
        let waiting = try #require(await apply(desired(controls: true), to: reconciler))
        #expect(waiting.lastError == "cephadm bootstrap failed: no space left")
        #expect(host.log.count == 2)

        clock.advance(by: CephClusterReconciler.bootstrapRetryDelay)
        let created = try #require(await apply(desired(controls: true), to: reconciler))
        #expect(created.optionalLastError == nil)
        #expect(created.observedGeneration == 1)
        #expect(host.log[2] == "remove \(fsid.uuidString.lowercased())")
    }

    @Test("A bootstrap that hangs since the agent's last run is reported")
    func hangingBootstrap() async throws {
        let reconciler = reconciler
        host.record = CephBootstrapRecord(
            clusterID: desired().clusterID, fsid: fsid.uuidString.lowercased(), state: .creating)
        host.onBootstrapCheck = { [clock] in
            clock.advance(by: CephClusterReconciler.bootstrapLimit)
            return true
        }
        let observed = try #require(await apply(desired(controls: true), to: reconciler))
        #expect(observed.lastError.contains("doesn't end"))
        #expect(host.log.isEmpty)
    }

    @Test("A new cluster doesn't wait because an earlier one failed")
    func failureOfAnotherCluster() async throws {
        let reconciler = reconciler
        host.bootstrapError = .commandFailed("no such image")
        _ = await apply(desired(controls: true), to: reconciler)
        host.bootstrapError = nil
        _ = await apply(nil, to: reconciler)
        let next = DesiredCephCluster(
            clusterId: UUID(), fsid: UUID(), generation: 1,
            controller: DesiredCephController(containerImage: "ceph:v21", needsBootstrap: true))
        let observed = try #require(await apply(next, to: reconciler))
        #expect(observed.optionalLastError == nil)
        #expect(host.clusters == [next.fsid.lowercased()])
    }

    @Test("A cluster that is canceled while its image is pulled isn't created")
    func canceled() async throws {
        let reconciler = reconciler
        host.whilePulling = { await reconciler.apply(nil) }
        #expect(await apply(desired(controls: true), to: reconciler) == nil)
        #expect(host.log == ["pull ceph:v20"])
        #expect(host.record == nil)
    }

    @Test("One that was canceled just before it was done makes way for the next")
    func canceledTooLate() async throws {
        let old = UUID().uuidString.lowercased()
        host.clusters = [old]
        host.record = CephBootstrapRecord(clusterID: UUID().uuidString, fsid: old, state: .created)
        let observed = try #require(await apply(desired(controls: true), to: reconciler))
        #expect(observed.optionalLastError == nil)
        #expect(host.clusters == [fsid.uuidString.lowercased()])
    }

    @Test("One that the control plane may have heard of stays when it is forgotten")
    func forgotten() async throws {
        let reconciler = reconciler
        _ = await apply(desired(controls: true), to: reconciler)
        #expect(host.record?.state == .reported)
        // The control plane's answer that it knows the cluster never got here.
        _ = await apply(nil, to: reconciler)
        let next = DesiredCephCluster(
            clusterId: UUID(), fsid: UUID(), generation: 1,
            controller: DesiredCephController(containerImage: "ceph:v20", needsBootstrap: true))
        let observed = try #require(await apply(next, to: reconciler))
        let old = fsid.uuidString.lowercased()
        #expect(observed.lastError == CephClusterError.otherCluster(old).description)
        #expect(host.clusters == [old])
    }

    @Test("One that was given up before anybody heard of it makes way for the next")
    func withdrawnWhileLooking() async throws {
        let reconciler = reconciler
        host.whileAsking = { await reconciler.apply(nil) }
        _ = await apply(desired(controls: true), to: reconciler)
        #expect(host.record?.state == .created)
        host.whileAsking = {}
        let next = DesiredCephCluster(
            clusterId: UUID(), fsid: UUID(), generation: 1,
            controller: DesiredCephController(containerImage: "ceph:v20", needsBootstrap: true))
        let observed = try #require(await apply(next, to: reconciler))
        #expect(observed.optionalLastError == nil)
        #expect(host.clusters == [next.fsid.lowercased()])
    }

    @Test("Another cluster's daemons are never removed")
    func foreignCluster() async throws {
        let other = UUID().uuidString.lowercased()
        host.clusters = [other]
        let observed = try #require(await apply(desired(controls: true), to: reconciler))
        #expect(observed.lastError == CephClusterError.otherCluster(other).description)
        #expect(host.log.isEmpty)
    }

    @Test(
        "What was created under a given-up identity is removed, by whichever host holds it", arguments: [true, false],
        [CephBootstrapRecord.State.created, .reported])
    func abandonedAttempt(controls: Bool, state: CephBootstrapRecord.State) async throws {
        let old = UUID().uuidString.lowercased()
        host.clusters = [old]
        host.record = CephBootstrapRecord(clusterID: clusterID.uuidString, fsid: old, state: state)
        let observed = try #require(await apply(desired(generation: 2, controls: controls), to: reconciler))
        #expect(observed.optionalLastError == nil)
        #expect(host.log.first == "remove \(old)")
        #expect(host.clusters == (controls ? [fsid.uuidString.lowercased()] : []))
    }

    @Test("A cluster that may hold data is never removed, whatever the control plane says")
    func clusterInUse() async throws {
        let old = UUID().uuidString.lowercased()
        host.clusters = [old]
        host.record = CephBootstrapRecord(clusterID: clusterID.uuidString, fsid: old, state: .inUse)
        let observed = try #require(await apply(desired(generation: 2, controls: true), to: reconciler))
        #expect(observed.lastError == CephClusterError.otherCluster(old).description)
        #expect(host.clusters == [old])
    }

    @Test("A cluster the control plane knows is never created a second time")
    func neverTwice() async throws {
        let observed = try #require(
            await apply(desired(key: Self.key, controls: true, needsBootstrap: false), to: reconciler))
        #expect(observed.lastError == CephClusterError.notAdministrator.description)
        #expect(host.log.isEmpty)
    }

    @Test("When the cluster stops answering, its last known health isn't repeated")
    func unreachable() async throws {
        let reconciler = reconciler
        _ = await apply(desired(controls: true), to: reconciler)
        clock.advance(by: .seconds(60))
        host.cephError = .commandFailed("ceph status failed: timed out")
        let observed = try #require(await apply(desired(controls: true, needsBootstrap: false), to: reconciler))
        #expect(observed.lastError == "ceph status failed: timed out")
        #expect(!observed.controller.hasStatus)
        #expect(observed.controller.monEndpoints.values == ["v2:10.0.0.1:3300"])
    }

    @Test("An older sync doesn't bring back what was replaced, and no cluster means no report")
    func staleAndGone() async throws {
        let reconciler = reconciler
        _ = await apply(desired(generation: 2), to: reconciler)
        let observed = try #require(await apply(desired(generation: 1), to: reconciler))
        #expect(observed.observedGeneration == 2)
        #expect(await reconciler.isNeeded)
        #expect(await apply(nil, to: reconciler) == nil)
        #expect(await reconciler.isNeeded == false)
    }

    @Test("The first monitor speaks only the encrypted protocol, also over IPv6")
    func plan() {
        let plan = CephBootstrapPlan(fsid: "f", image: "i", address: "fd00::1", clusterNetwork: nil)
        #expect(plan.monAddress == "[v2:[fd00::1]:3300]")
        #expect(plan.initialConfig.contains("ms_bind_msgr1 = false\n"))
        #expect(plan.initialConfig.contains("\nms_client_mode = secure\n"))
        #expect(plan.initialConfig.contains("\nms_mon_client_mode = secure\n"))
        #expect(plan.initialConfig.hasSuffix("\n[osd]\nosd_memory_target_autotune = false\n"))
    }
}

private final class ManualClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(by duration: Duration) { instant.withLock { $0 += duration } }
}

/// Only one task at a time uses it, and the tests look at it in between.
private final class FakeCephHost: CephClusterHosting, @unchecked Sendable {
    var missing: [String] = []
    var key: String?
    var record: CephBootstrapRecord?
    var clusters: Set<String> = []
    var bootstrapError: CephClusterError?
    var whilePulling: () async -> Void = {}
    var cephError: CephClusterError?
    var cephCalls = 0
    var whileAsking: () async -> Void = {}
    var log: [String] = []
    var onBootstrapCheck: () -> Bool = { false }

    func missingPrerequisites() async -> [String] { missing }
    func hostname() async -> String { "node-1" }
    func address() async -> CephHostAddress? { CephHostAddress(ip: "10.0.0.1", network: "10.0.0.0/24") }
    func authorizedOrchestratorKey() async throws -> String? { key }
    func authorizeOrchestrator(key: String) async throws { self.key = key }
    func bootstrapRecord() async throws -> CephBootstrapRecord? { record }
    func save(_ record: CephBootstrapRecord?) async throws { self.record = record }
    func localClusters() async throws -> Set<String> { clusters }
    func isBootstrapRunning(fsid: String) async throws -> Bool { onBootstrapCheck() }
    func pullImage(_ image: String) async throws {
        log.append("pull \(image)")
        await whilePulling()
    }

    func bootstrap(_ plan: CephBootstrapPlan) async throws {
        log.append("bootstrap \(plan.fsid) on \(plan.address)")
        // cephadm leaves what it made behind when it fails.
        clusters.insert(plan.fsid)
        if let bootstrapError { throw bootstrapError }
    }

    func removeCluster(fsid: String) async throws {
        log.append("remove \(fsid)")
        clusters.remove(fsid)
    }

    func ceph(_ arguments: [String], fsid: String) async throws -> Data {
        cephCalls += 1
        await whileAsking()
        if let cephError { throw cephError }
        return switch arguments[0] {
        case "cephadm": Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIP ceph-cluster\n".utf8)
        case "mon": CephSamples.monDump
        default: CephSamples.status
        }
    }
}

/// Printed by Ceph 20.2.6, shortened.
enum CephSamples {
    static let monDump = Data(
        """
        {"epoch":1,"fsid":"x","mons":[{"rank":0,"name":"node-1","public_addrs":{"addrvec":[
        {"type":"v2","addr":"10.0.0.1:3300","nonce":0}]},"addr":"10.0.0.1:3300/0"}],"quorum":[0]}
        """.utf8)
    static let status = Data(
        """
        {"fsid":"x","health":{"status":"HEALTH_WARN","checks":{
        "OSD_DOWN":{"severity":"HEALTH_ERR","summary":{"message":"1 osds down","count":1},"muted":false},
        "MUTED":{"severity":"HEALTH_WARN","summary":{"message":"quiet","count":1},"muted":true}},"mutes":[]},
        "quorum":[0],"quorum_names":["node-1"],"monmap":{"epoch":1,"num_mons":3},
        "osdmap":{"epoch":5,"num_osds":4,"num_up_osds":3,"num_in_osds":2,"num_remapped_pgs":0},
        "pgmap":{"num_pgs":1,"data_bytes":5,"bytes_used":100,"bytes_avail":900,"bytes_total":1000}}
        """.utf8)
}
