import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Taking disks and hosts out of a managed Ceph cluster, and upgrading it")
struct CephClusterRemovalTests {
    private let host = FakeCephHost()
    private let clusterID = UUID()
    private let fsid = UUID()
    private let reconciler: CephClusterReconciler
    private var ceph: FakeCeph { host.ceph }

    init() {
        host.clusters = [fsid.uuidString.lowercased()]
        reconciler = CephClusterReconciler(host: host, logger: Logger(label: "test"))
    }

    private func node(_ number: Int, monitor: Bool = true, disks: [String]? = nil) -> DesiredCephHost {
        DesiredCephHost(
            hostname: "node-\(number)", address: "10.0.0.\(number)", network: "10.0.0.0/24", runsMonitor: monitor,
            devicePaths: disks ?? ["/dev/disk/by-id/wwn-\(number)"])
    }

    @discardableResult
    private func apply(
        _ generation: Int64, hosts: [DesiredCephHost], departures: [DesiredCephDeparture] = [],
        osdRemovals: [DesiredCephOsdRemoval] = [], upgrade: DesiredCephUpgrade? = nil
    ) async throws -> ObservedCephCluster {
        ceph.changes = []
        await reconciler.apply(
            DesiredCephCluster(
                clusterId: clusterID, fsid: fsid, generation: generation, orchestratorKey: FakeCeph.key,
                controller: DesiredCephController(
                    containerImage: "ceph:v20", needsBootstrap: false, hosts: hosts,
                    pool: DesiredCephPool(name: "strato", replicaCount: 3), departures: departures,
                    osdRemovals: osdRemovals, upgrade: upgrade)))
        await reconciler.settle()
        return try #require(await reconciler.observed)
    }

    /// A cluster of `count` hosts with one disk each.
    private func start(_ count: Int) async throws -> [DesiredCephHost] {
        let hosts = (1...count).map { node($0, monitor: $0 <= 3) }
        for _ in 1...2 { try await apply(1, hosts: hosts) }
        #expect(ceph.osds.count == count)
        return hosts
    }

    private func osd(_ id: Int64, in observed: ObservedCephCluster) -> ObservedCephOsd? {
        observed.controller.osds.values.first { $0.id == id }
    }

    // MARK: Disks

    @Test("A dead disk is written off at once, and the next one of its host gets its number")
    func replacingDeadDisk() async throws {
        let hosts = try await start(3)
        ceph.osds[1].isUp = false
        ceph.groupState = "active+undersized+degraded"
        let removal = DesiredCephOsdRemoval(osdId: 1, keepsId: true)

        var observed = try await apply(2, hosts: [hosts[0], node(2, disks: []), hosts[2]], osdRemovals: [removal])
        #expect(
            ceph.changes == [
                "orch set-unmanaged osd.strato-node-2", "orch daemon rm osd.1 --force",
                "osd destroy 1 --yes-i-really-mean-it",
            ])
        #expect(osd(1, in: observed)?.isDestroyed == true)
        #expect(observed.observedGeneration == 2)
        observed = try await apply(2, hosts: [hosts[0], node(2, disks: []), hosts[2]], osdRemovals: [removal])
        #expect(ceph.changes.isEmpty)

        let replaced = [hosts[0], node(2, disks: ["/dev/disk/by-id/new"]), hosts[2]]
        for _ in 1...2 { observed = try await apply(3, hosts: replaced) }
        #expect(ceph.osds.map(\.path)[1] == "/dev/disk/by-id/new")
        #expect(osd(1, in: observed)?.isUp == true)
        #expect(observed.observedGeneration == 3)
    }

    @Test("A new disk isn't mistaken for the one that had its number while its daemon starts")
    func replacedDiskStarting() async throws {
        let hosts = try await start(3)
        ceph.osds[1].isDestroyed = true
        ceph.disks["node-2"] = ["/dev/disk/by-id/new"]
        ceph.startsLater = true
        let replaced = [hosts[0], node(2, disks: ["/dev/disk/by-id/new"]), hosts[2]]
        var observed = ObservedCephCluster()
        for _ in 1...2 { observed = try await apply(2, hosts: replaced) }
        #expect(ceph.osds[1].path == "/dev/disk/by-id/new")
        #expect(osd(1, in: observed)?.optionalDevicePath == nil)
        #expect(osd(1, in: observed)?.hostname == "node-2")
        #expect(observed.phase == "preparing disks on node-2")
        #expect(observed.observedGeneration == 1)

        (ceph.osds[1].isUp, ceph.osds[1].isNew) = (true, false)
        observed = try await apply(2, hosts: replaced)
        #expect(osd(1, in: observed)?.optionalDevicePath == "/dev/vdb")
        #expect(observed.observedGeneration == 2)
    }

    @Test("The warning about a dead disk's crash ends once the disk is replaced, and others stay")
    func settledCrashes() async throws {
        let hosts = try await start(3)
        ceph.busy = ["node-1"]
        ceph.crashes = [
            ("2026-12-25T02:00:00.000000Z", "osd.1"), ("2026-12-25T02:00:01.000000Z", "osd.2"),
            ("2026-12-25T02:00:02.000000Z", "mon.gone"), ("2026-12-25T02:00:03.000000Z", "client.other"),
        ]
        ceph.osds[1].isUp = false
        try await apply(2, hosts: hosts)
        #expect(ceph.changes == ["crash archive 2026-12-25T02:00:02.000000Z_x"])

        ceph.osds[1].isDestroyed = true
        ceph.disks["node-2"] = ["/dev/disk/by-id/new"]
        let replaced = [hosts[0], node(2, disks: ["/dev/disk/by-id/new"]), hosts[2]]
        for _ in 1...2 { try await apply(3, hosts: replaced) }
        #expect(ceph.crashes.map(\.daemon) == ["osd.2", "client.other"])

        // Ceph can also hear of a crash only after the new disk is in.
        ceph.crashes.append(("2026-12-25T02:00:00.000000Z", "osd.1"))
        ceph.crashes.append(("2026-12-25T04:00:00.000000Z", "osd.1"))
        try await apply(4, hosts: replaced)
        #expect(ceph.crashes.map(\.timestamp).last == "2026-12-25T04:00:00.000000Z")
        #expect(ceph.crashes.map(\.daemon) == ["osd.2", "client.other", "osd.1"])
    }

    @Test("A dead disk stays while some data can't be read without it")
    func lastCopy() async throws {
        let hosts = try await start(3)
        ceph.osds[1].isUp = false
        for state in ["down", "stale+active+clean", "undersized+degraded+peered"] {
            ceph.groupState = state
            let observed = try await apply(
                2, hosts: [hosts[0], node(2, disks: []), hosts[2]],
                osdRemovals: [DesiredCephOsdRemoval(osdId: 1, keepsId: true)])
            #expect(observed.phase == "waiting until all data is available without osd.1")
            #expect(observed.observedGeneration == 1)
        }
        #expect(ceph.osds.count == 3)
        #expect(!ceph.osds[1].isDestroyed)
    }

    @Test("A working disk is emptied first, and only then the change is done")
    func removingWorkingDisk() async throws {
        let hosts = try await start(4)
        let fewer = Array(hosts[0...2]) + [node(4, monitor: false, disks: [])]
        let removal = DesiredCephOsdRemoval(osdId: 3, keepsId: false)
        var observed = try await apply(2, hosts: fewer, osdRemovals: [removal])
        #expect(ceph.changes == ["orch set-unmanaged osd.strato-node-4", "orch osd rm 3 --zap"])
        #expect(observed.phase == "moving data off osd.3")

        observed = try await apply(2, hosts: fewer, osdRemovals: [removal])
        #expect(ceph.changes.isEmpty)
        #expect(osd(3, in: observed)?.remainingGroups == 12)
        #expect(observed.observedGeneration == 1)

        ceph.finishRemovals()
        observed = try await apply(2, hosts: fewer, osdRemovals: [removal])
        #expect(ceph.osds.count == 3)
        #expect(observed.optionalPhase == nil)
        #expect(observed.observedGeneration == 2)
    }

    @Test("A disk that Ceph emptied and stopped is left for Ceph to erase")
    func erasingDisk() async throws {
        let hosts = try await start(4)
        let fewer = Array(hosts[0...2]) + [node(4, monitor: false, disks: [])]
        let removal = DesiredCephOsdRemoval(osdId: 3, keepsId: false)
        try await apply(2, hosts: fewer, osdRemovals: [removal])
        (ceph.osds[3].isEmptied, ceph.osds[3].isUp) = (true, false)

        var observed = try await apply(2, hosts: fewer, osdRemovals: [removal])
        #expect(ceph.changes.isEmpty)
        #expect(observed.phase == "erasing the disk of osd.3")
        #expect(observed.observedGeneration == 1)

        ceph.finishRemovals()
        observed = try await apply(2, hosts: fewer, osdRemovals: [removal])
        #expect(observed.optionalPhase == nil)
        #expect(observed.observedGeneration == 2)
    }

    @Test("A disk that dies while it is emptied is written off")
    func dyingWhileEmptied() async throws {
        let hosts = try await start(4)
        let fewer = Array(hosts[0...2]) + [node(4, monitor: false, disks: [])]
        let removal = DesiredCephOsdRemoval(osdId: 3, keepsId: false)
        try await apply(2, hosts: fewer, osdRemovals: [removal])
        ceph.osds[3].isUp = false
        try await apply(2, hosts: fewer, osdRemovals: [removal])
        #expect(
            ceph.changes == [
                "orch osd rm stop 3", "orch daemon rm osd.3 --force", "osd purge 3 --yes-i-really-mean-it",
            ])
    }

    @Test("A disk that was to go can stay after all")
    func keepingDisk() async throws {
        let hosts = try await start(4)
        try await apply(
            2, hosts: Array(hosts[0...2]) + [node(4, monitor: false, disks: [])],
            osdRemovals: [DesiredCephOsdRemoval(osdId: 3, keepsId: true)])
        #expect(ceph.osds[3].isQueued)
        let observed = try await apply(3, hosts: hosts)
        #expect(ceph.changes == ["osd on node-4", "orch osd rm stop 3"])
        #expect(!ceph.osds[3].isQueued)
        #expect(observed.observedGeneration == 3)
    }

    @Test("A number that was kept for a new disk can be given up")
    func purging() async throws {
        let hosts = try await start(3)
        ceph.osds[2].isDestroyed = true
        ceph.disks["node-3"] = nil
        try await apply(
            2, hosts: [hosts[0], hosts[1], node(3, disks: [])],
            osdRemovals: [DesiredCephOsdRemoval(osdId: 2, keepsId: false)])
        #expect(ceph.changes == ["osd purge 2 --yes-i-really-mean-it"])
    }

    // MARK: Hosts

    @Test("A host leaves when its data has moved and its daemons have stopped")
    func draining() async throws {
        let hosts = try await start(4)
        ceph.busy = ["node-3"]
        let rest = [hosts[0], hosts[1], node(4)]
        let departure = [DesiredCephDeparture(hostname: "node-3", isLost: false)]
        var observed = try await apply(2, hosts: rest, departures: departure)
        #expect(
            ceph.changes == [
                "orch host add node-4 10.0.0.4 --labels _admin", "mon on node-1,node-2,node-4",
                "orch set-unmanaged osd.strato-node-3", "orch host drain node-3 --force --zap-osd-devices",
            ])
        #expect(observed.phase == "moving data off node-3")

        observed = try await apply(2, hosts: rest, departures: departure)
        #expect(ceph.changes.isEmpty)
        #expect(observed.controller.hosts.values.first { $0.hostname == "node-3" }?.remainingDaemons == 2)

        ceph.finishRemovals()
        observed = try await apply(2, hosts: rest, departures: departure)
        #expect(observed.phase == "stopping Ceph's daemons on node-3")
        ceph.busy = []
        observed = try await apply(2, hosts: rest, departures: departure)
        #expect(ceph.changes == ["orch rm osd.strato-node-3 --force", "orch host rm node-3 --rm-crush-entry"])
        #expect(observed.controller.hosts.values.map(\.hostname) == ["node-1", "node-2", "node-4"])
        #expect(observed.observedGeneration == 2)
    }

    @Test("A dead disk doesn't keep its host from leaving")
    func drainingWithDeadDisk() async throws {
        let hosts = try await start(4)
        let departure = [DesiredCephDeparture(hostname: "node-4", isLost: false)]
        try await apply(2, hosts: Array(hosts[0...2]), departures: departure)
        ceph.osds[3].isUp = false
        try await apply(2, hosts: Array(hosts[0...2]), departures: departure)
        #expect(
            ceph.changes == [
                "orch osd rm stop 3", "orch daemon rm osd.3 --force", "osd purge 3 --yes-i-really-mean-it",
            ])
    }

    @Test("A host that was to leave can stay after all")
    func keepingHost() async throws {
        let hosts = try await start(4)
        try await apply(
            2, hosts: Array(hosts[0...2]), departures: [DesiredCephDeparture(hostname: "node-4", isLost: false)])
        #expect(ceph.osds[3].isQueued)
        let observed = try await apply(3, hosts: hosts)
        #expect(ceph.changes.first == "orch host drain stop node-4")
        #expect(!ceph.osds[3].isQueued)
        #expect(!ceph.unmanaged.contains("node-4"))
        #expect(observed.observedGeneration == 3)
    }

    @Test("A lost host is written off once Ceph sees that it is gone and nothing needs it")
    func lostHost() async throws {
        let hosts = try await start(4)
        let departure = [DesiredCephDeparture(hostname: "node-4", isLost: true)]
        var observed = try await apply(2, hosts: Array(hosts[0...2]), departures: departure)
        #expect(observed.phase == "waiting until Ceph sees that node-4 is offline")
        ceph.offline = ["node-4"]
        ceph.groupState = "down"
        observed = try await apply(2, hosts: Array(hosts[0...2]), departures: departure)
        #expect(observed.phase == "waiting until all data is available without node-4")
        #expect(ceph.changes.isEmpty)
        ceph.groupState = "active+clean"
        observed = try await apply(2, hosts: Array(hosts[0...2]), departures: departure)
        #expect(ceph.changes == ["orch rm osd.strato-node-4 --force", "orch host rm node-4 --offline --force"])
        #expect(observed.observedGeneration == 2)
    }

    @Test("A host that is out lets the orchestrator in no more")
    func excludedHost() async throws {
        host.key = FakeCeph.key
        // Nothing says that the key is gone while the file can't be read.
        host.keyError = .commandFailed("Input/output error")
        await reconciler.apply(DesiredCephCluster(clusterId: clusterID, fsid: fsid, generation: 4, isExcluded: true))
        await reconciler.settle()
        #expect(await reconciler.observed?.lastError == "Input/output error")
        #expect(await reconciler.observed?.observedGeneration != 4)
        host.keyError = nil
        await reconciler.apply(DesiredCephCluster(clusterId: clusterID, fsid: fsid, generation: 4, isExcluded: true))
        await reconciler.settle()
        #expect(host.key == nil)
        let observed = try #require(await reconciler.observed)
        #expect(!observed.hasOrchestratorKey)
        #expect(observed.observedGeneration == 4)
    }

    // MARK: Version

    @Test("An upgrade is started once and followed to its end")
    func upgrading() async throws {
        let hosts = try await start(3)
        let upgrade = DesiredCephUpgrade(image: "ceph:v21", attempt: 2)
        var observed = try await apply(2, hosts: hosts, upgrade: upgrade)
        #expect(ceph.changes == ["config-key set strato/upgrade 2 ceph:v21", "orch upgrade start --image ceph:v21"])
        #expect(observed.phase == "upgrading Ceph")

        ceph.upgrade = ["progress": "3/9 daemons upgraded", "message": "Upgrading osd daemons", "is_paused": false]
        ceph.versions = ["20.2.6", "21.2.0"]
        observed = try await apply(2, hosts: hosts, upgrade: upgrade)
        #expect(ceph.changes.isEmpty)
        #expect(observed.controller.version == "20.2.6, 21.2.0")
        #expect(
            observed.controller.upgrade
                == ObservedCephUpgrade(
                    attempt: 2, isDone: false, progress: "3/9 daemons upgraded", message: "Upgrading osd daemons"))

        (ceph.upgrade, ceph.versions) = (nil, ["21.2.0"])
        observed = try await apply(2, hosts: hosts, upgrade: upgrade)
        #expect(observed.controller.upgrade == ObservedCephUpgrade(attempt: 2, isDone: true))
        #expect(observed.observedGeneration == 2)
        try await apply(3, hosts: hosts)
        #expect(ceph.changes == ["config-key rm strato/upgrade"])
    }

    @Test("An upgrade that stopped at an error says why, and goes on when it is asked for again")
    func failingUpgrade() async throws {
        let hosts = try await start(3)
        try await apply(2, hosts: hosts, upgrade: DesiredCephUpgrade(image: "ceph:v21", attempt: 2))
        ceph.upgrade = ["progress": "", "message": "Error: UPGRADE_FAILED_PULL: no such image", "is_paused": true]
        let observed = try await apply(2, hosts: hosts, upgrade: DesiredCephUpgrade(image: "ceph:v21", attempt: 2))
        #expect(ceph.changes.isEmpty)
        #expect(observed.lastError == "Ceph's upgrade stopped. Error: UPGRADE_FAILED_PULL: no such image")
        #expect(observed.controller.upgrade.error == "Error: UPGRADE_FAILED_PULL: no such image")

        try await apply(3, hosts: hosts, upgrade: DesiredCephUpgrade(image: "ceph:v21", attempt: 3))
        #expect(ceph.changes == ["config-key set strato/upgrade 3 ceph:v21", "orch upgrade start --image ceph:v21"])
        try await apply(4, hosts: hosts, upgrade: DesiredCephUpgrade(image: "ceph:v22", attempt: 4))
        #expect(ceph.changes.first == "orch upgrade stop")
        try await apply(5, hosts: hosts)
        #expect(ceph.changes == ["orch upgrade stop", "config-key rm strato/upgrade"])
        #expect(ceph.upgrade == nil)
    }

    @Test("An upgrade that a host's outage stopped goes on under a new manager, which looks at the host again")
    func upgradeAfterOutage() async throws {
        let hosts = try await start(3)
        try await apply(2, hosts: hosts, upgrade: DesiredCephUpgrade(image: "ceph:v21", attempt: 2))
        ceph.upgrade = ["progress": "", "message": "Error: UPGRADE_OFFLINE_HOST", "is_paused": true]
        ceph.offline = ["node-2"]

        let again = DesiredCephUpgrade(image: "ceph:v21", attempt: 3)
        let observed = try await apply(3, hosts: hosts, upgrade: again)
        #expect(ceph.changes == ["config-key set strato/upgrade 3+mgr ceph:v21", "mgr fail"])
        #expect(observed.phase == "waiting for Ceph's manager")
        #expect(observed.lastError.isEmpty)
        // It may really be offline. Then Ceph says so.
        try await apply(3, hosts: hosts, upgrade: again)
        #expect(ceph.changes == ["config-key set strato/upgrade 3 ceph:v21", "orch upgrade start --image ceph:v21"])
        ceph.upgrade = nil
        try await apply(3, hosts: hosts, upgrade: again)
        #expect(!ceph.changes.contains("mgr fail"))
    }

    @Test(
        "An upgrade that somebody stopped is started again, also when no daemon had changed yet",
        arguments: [["20.2.6", "21.2.0"], ["20.2.6"]])
    func interruptedUpgrade(versions: [String]) async throws {
        let hosts = try await start(3)
        let upgrade = DesiredCephUpgrade(image: "ceph:v21", attempt: 2)
        try await apply(2, hosts: hosts, upgrade: upgrade)
        (ceph.upgrade, ceph.versions, ceph.outdatedDaemons) = (nil, versions, ["mon.node-1"])
        let observed = try await apply(2, hosts: hosts, upgrade: upgrade)
        #expect(ceph.changes.last == "orch upgrade start --image ceph:v21")
        #expect(!observed.controller.upgrade.isDone)
    }
}
