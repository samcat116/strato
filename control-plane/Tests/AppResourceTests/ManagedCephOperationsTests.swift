import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("Taking disks and hosts out of a managed Ceph cluster, and upgrading it", .serialized, .postgresFixture)
struct ManagedCephOperationsTests {
    private struct ErrorBody: Content { let reason: String }

    private struct Cluster {
        let fixture: ManagedCephFixture
        let hosts: [String: UUID]
        /// Host "a".
        let controller: UUID

        func desired(_ host: String = "a") async throws -> DesiredCephCluster {
            try #require(try await fixture.desired(hosts[host]!))
        }

        func management() async throws -> ManagedCephClusterResponse {
            try #require(try await fixture.current().management)
        }

        func host(_ name: String) async throws -> ManagedCephClusterResponse.Host {
            try #require(try await management().hosts.first { $0.name == name })
        }

        func report(_ osds: [ObservedCephOsd], change: (inout ObservedCephCluster) -> Void = { _ in }) async throws {
            try await fixture.reportController(controller, name: "a", osds: osds, change: change)
        }

        func disk(_ host: String) async throws -> StorageDevice {
            try #require(
                try await StorageDevice.query(on: fixture.app.db).filter(\.$identityValue == "disk-\(host)").first())
        }
    }

    /// OSD 0 is on host "a", 1 on "b", and so on.
    private func osds(
        _ names: [String] = ["a", "b", "c", "d"], down: String? = nil, destroyed: String? = nil, used: Int64 = 100
    ) -> [ObservedCephOsd] {
        ["a", "b", "c", "d"].enumerated().filter { names.contains($0.element) }.map { (index: Int, name: String) in
            ObservedCephOsd(
                id: Int64(index), hostname: name, devicePath: "/dev/sdb", deviceId: "QEMU_disk-\(name)",
                isUp: name != down && name != destroyed, isIn: name != destroyed, capacityBytes: 1000, usedBytes: used,
                isDestroyed: name == destroyed)
        }
    }

    /// Hosts with one disk each, which Ceph has taken.
    private func withCluster(
        _ names: [String] = ["a", "b", "c", "d"], copies: Int? = nil, _ test: (Cluster) async throws -> Void
    ) async throws {
        try await withManagedCephFixture { fixture in
            var hosts: [String: UUID] = [:]
            for name in names { hosts[name] = try await fixture.addAgent(name) }
            let controller = try await fixture.createWithMembers(hosts, copies: copies)
            for (name, agent) in hosts { try await fixture.addDisk("disk-\(name)", to: agent) }
            try await fixture.reportController(controller, name: "a", osds: osds(names))
            try await test(Cluster(fixture: fixture, hosts: hosts, controller: controller))
        }
    }

    private func reason(_ response: TestingHTTPResponse) throws -> String {
        #expect(response.status == .conflict)
        return try response.content.decode(ErrorBody.self).reason
    }

    // MARK: Disks

    @Test("A broken disk is given up at once, and the next one of the host gets its number")
    func replaceBrokenDisk() async throws {
        try await withCluster(["a", "b", "c"]) { cluster in
            let fixture = cluster.fixture
            let names = ["a", "b", "c"]
            try await cluster.report(osds(names, down: "b"))
            let response = try await fixture.send(.DELETE, fixture.path("/osds/1?replace=true"))
            #expect(response.status == .accepted)

            var controller = try await cluster.desired().controller
            #expect(controller.osdRemovals.values == [DesiredCephOsdRemoval(osdId: 1, keepsId: true)])
            #expect(controller.hosts.values.map(\.devicePaths.values.count) == [1, 0, 1])
            var disk = try await cluster.disk("b")
            #expect(disk.state == .faulted)
            #expect(disk.role == .unassigned)
            #expect(try await cluster.host("b").disks.map(\.state) == [.leaving])

            try await cluster.report(osds(names, destroyed: "b"))
            controller = try await cluster.desired().controller
            #expect(controller.osdRemovals.values.isEmpty)
            disk = try await cluster.disk("b")
            #expect(disk.osdId == nil)
            let left = try await cluster.host("b").disks
            #expect(left.map(\.state) == [.replaceable])
            #expect(left.map(\.osdId) == [1])

            // The broken disk can't be given to Ceph again, but a new one can.
            #expect(try await fixture.setEligible(true, disk: disk.requireID()).status == .conflict)
            try await fixture.addDisk("fresh", to: cluster.hosts["b"]!, path: "/dev/sdc")
            let desired = try await cluster.desired()
            #expect(desired.controller.hosts.values.map(\.devicePaths.values.count) == [1, 1, 1])
        }
    }

    @Test("A disk that works is emptied first, if the others have room for its data")
    func removeWorkingDisk() async throws {
        try await withCluster { cluster in
            let fixture = cluster.fixture
            #expect(try await fixture.send(.DELETE, fixture.path("/osds/3")).status == .accepted)
            var controller = try await cluster.desired().controller
            #expect(controller.osdRemovals.values == [DesiredCephOsdRemoval(osdId: 3, keepsId: false)])
            #expect(try await cluster.disk("d").state == .available)

            // Three hosts are left with a disk, one for each copy.
            let refusal = try await fixture.send(.DELETE, fixture.path("/osds/2"))
            #expect(try reason(refusal).contains("no room"))

            // Not after all.
            #expect(try await fixture.send(.PUT, fixture.path("/osds/3")).status == .accepted)
            controller = try await cluster.desired().controller
            #expect(controller.osdRemovals.values.isEmpty)
            #expect(controller.hosts.values.map(\.devicePaths.values.count) == [1, 1, 1, 1])
            #expect(try await cluster.disk("d").role == .osd)

            // Now all the way.
            #expect(try await fixture.send(.DELETE, fixture.path("/osds/3")).status == .accepted)
            let leaving = osds().map { osd in
                var osd = osd
                if osd.id == 3 { osd.remainingGroups = 7 }
                return osd
            }
            try await cluster.report(leaving) { $0.phase = "Moving data" }
            #expect(try await cluster.host("d").disks.first?.remainingGroups == 7)
            #expect(try await cluster.host("d").disks.first?.state == .leaving)
            try await cluster.report(osds(["a", "b", "c"]))
            #expect(try await cluster.desired().controller.osdRemovals.values.isEmpty)
            #expect(try await cluster.host("d").disks.isEmpty)
        }
    }

    @Test("Disks stay when the rest is too full, their host is offline, or there is no such OSD")
    func diskRefusals() async throws {
        try await withCluster { cluster in
            let fixture = cluster.fixture
            try await cluster.report(osds(used: 700))
            #expect(try reason(try await fixture.send(.DELETE, fixture.path("/osds/3"))).contains("no room"))
            #expect(try await fixture.send(.DELETE, fixture.path("/osds/9")).status == .notFound)
            #expect(try await fixture.send(.DELETE, fixture.path("/osds/x")).status == .badRequest)

            try await fixture.setOnline(false, agent: cluster.hosts["d"]!)
            try await cluster.report(osds(down: "d"))
            #expect(
                try reason(try await fixture.send(.DELETE, fixture.path("/osds/3?replace=true"))).contains("offline"))
            let member = try await fixture.send(.DELETE, fixture.path("/osds/3"), token: fixture.memberToken)
            #expect(member.status == .forbidden)
        }
    }

    // MARK: Hosts

    @Test("A host is emptied, leaves, and only then its agent may go")
    func drainHost() async throws {
        try await withCluster { cluster in
            let fixture = cluster.fixture
            let d = cluster.hosts["d"]!
            let deletion = try await fixture.send(.DELETE, "/api/agents/\(d)")
            #expect(try reason(deletion).contains("belongs to its site's Ceph cluster"))

            #expect(try await fixture.send(.DELETE, fixture.path("/hosts/\(d)")).status == .accepted)
            let controller = try await cluster.desired().controller
            #expect(controller.departures.values == [DesiredCephDeparture(hostname: "d", isLost: false)])
            #expect(controller.hosts.values.map(\.hostname) == ["a", "b", "c"])
            // Its orchestrator still has to get in.
            var own = try await cluster.desired("d")
            #expect(!own.isExcluded)
            #expect(own.optionalOrchestratorKey == ManagedCephFixture.key)

            try await cluster.report(osds()) {
                $0.controller.hosts.values.append(
                    ObservedCephHost(hostname: "d", isEnrolled: true, remainingDaemons: 2))
            }
            var host = try await cluster.host("d")
            #expect(host.departure?.isDone == false)
            #expect(host.departure?.remainingDaemons == 2)
            #expect(host.disks.map(\.state) == [.leaving])
            #expect(try await fixture.send(.DELETE, "/api/agents/\(d)").status == .conflict)

            try await cluster.report(osds(["a", "b", "c"]))
            host = try await cluster.host("d")
            #expect(host.departure?.isDone == true)
            #expect(!host.isMember)
            // The orchestrator can still log in there.
            #expect(try await fixture.send(.DELETE, "/api/agents/\(d)").status == .conflict)
            #expect(try await cluster.disk("d").role == .unassigned)
            own = try await cluster.desired("d")
            #expect(own.isExcluded)
            #expect(own.optionalOrchestratorKey == nil)
            #expect(try await cluster.desired().controller.departures.values.isEmpty)

            // It doesn't come back by itself, but when it is let in.
            try await fixture.reportMember(d, name: "d")
            let row = try #require(try await Agent.find(d, on: fixture.app.db))
            try await ManagedCephCluster.requireNoPart(of: row, before: "leaving", on: fixture.app.db)
            #expect(try await cluster.desired().controller.hosts.values.count == 3)
            #expect(try await fixture.send(.PUT, fixture.path("/hosts/\(d)")).status == .accepted)
            #expect(try await !cluster.desired("d").isExcluded)
            try await fixture.reportMember(d, name: "d")
            #expect(try await cluster.desired().controller.hosts.values.map(\.hostname) == ["a", "b", "c", "d"])
        }
    }

    @Test("A host that is leaving can stay after all, also when the site takes no new ones")
    func stay() async throws {
        try await withCluster { cluster in
            let fixture = cluster.fixture
            let before = try await cluster.desired().controller.hosts
            let d = cluster.hosts["d"]!
            #expect(try await fixture.send(.DELETE, fixture.path("/hosts/\(d)")).status == .accepted)
            let site = try #require(try await Site.find(fixture.site.id, on: fixture.app.db))
            site.status = .draining
            try await site.save(on: fixture.app.db)
            #expect(try await fixture.send(.PUT, fixture.path("/hosts/\(d)")).status == .accepted)
            let controller = try await cluster.desired().controller
            #expect(controller.departures.values.isEmpty)
            #expect(controller.hosts == before)
        }
    }

    @Test("A host leaves without its data only when it is offline, and the controller never does")
    func hostRefusals() async throws {
        try await withCluster { cluster in
            let fixture = cluster.fixture
            let d = cluster.hosts["d"]!
            #expect(
                try reason(try await fixture.send(.DELETE, fixture.path("/hosts/\(cluster.controller)")))
                    .contains("storage controller"))
            #expect(
                try reason(try await fixture.send(.DELETE, fixture.path("/hosts/\(d)?lost=true"))).contains("online"))

            try await fixture.setOnline(false, agent: d)
            #expect(try reason(try await fixture.send(.DELETE, fixture.path("/hosts/\(d)"))).contains("offline"))
            #expect(try await fixture.send(.DELETE, fixture.path("/hosts/\(d)?lost=true")).status == .accepted)
            let departures = try await cluster.desired().controller.departures.values
            #expect(departures == [DesiredCephDeparture(hostname: "d", isLost: true)])

            // Copies need three hosts, and "d" is going already.
            let c = cluster.hosts["c"]!
            #expect(try reason(try await fixture.send(.DELETE, fixture.path("/hosts/\(c)"))).contains("no room"))
        }
    }

    @Test("The agent of a lost host can be removed, but changes its site only once the cluster's key is gone")
    func lostHostKeepsKey() async throws {
        try await withCluster(["a", "b", "c", "d"]) { cluster in
            let fixture = cluster.fixture
            let d = cluster.hosts["d"]!
            try await fixture.setOnline(false, agent: d)
            _ = try await fixture.send(.DELETE, fixture.path("/hosts/\(d)?lost=true"))
            try await cluster.report(osds(["a", "b", "c"]))

            let row = try #require(try await Agent.find(d, on: fixture.app.db))
            func release(mayBeLost: Bool = false) async throws {
                try await ManagedCephCluster.requireNoPart(
                    of: row, before: "leaving", mayBeLost: mayBeLost, on: fixture.app.db)
            }
            try await release(mayBeLost: true)
            await #expect(throws: Abort.self) { try await release() }

            // It is back, but can't tell what is in the file.
            let desired = try await cluster.desired("d")
            #expect(desired.isExcluded)
            var observed = ObservedCephCluster(
                clusterId: desired.clusterID, observedGeneration: 0, lastError: "Input/output error",
                failedGeneration: desired.generation, hostname: "d")
            try await fixture.report(observed, from: d)
            await #expect(throws: Abort.self) { try await release() }

            observed.clearLastError()
            observed.clearFailedGeneration()
            try await fixture.report(observed, from: d)
            try await release()
        }
    }

    @Test("A site that is being emptied gives Ceph no new hosts and disks, and keeps what it has")
    func drainingSite() async throws {
        try await withCluster(["a", "b", "c"]) { cluster in
            let fixture = cluster.fixture
            let before = try await cluster.desired().controller.hosts
            let spare = try await fixture.addDisk("spare", to: cluster.hosts["b"]!, path: "/dev/sdc", mark: false)
            let site = try #require(try await Site.find(fixture.site.id, on: fixture.app.db))
            site.status = .draining
            try await site.save(on: fixture.app.db)

            #expect(try reason(try await fixture.setEligible(true, disk: spare)).contains("isn't active"))
            let late = try await fixture.addAgent("late")
            try await fixture.reportMember(late, name: "late")
            #expect(try await cluster.desired().controller.hosts == before)
            #expect(try await cluster.management().notices.contains { $0.contains("isn't active") })
        }
    }

    // MARK: Upgrades

    // MARK: Copies

    @Test("One host with a disk is enough for a single copy, and the cluster says what that means")
    func singleCopy() async throws {
        try await withManagedCephFixture { fixture in
            #expect(try await fixture.create(copies: 2).status == .badRequest)
            let host = try await fixture.addAgent("a")
            _ = try await fixture.createWithMembers(["a": host], copies: 1)
            var management = try #require(try await fixture.current().management)
            #expect(management.replicaCount == 1)
            #expect(management.notices.contains { $0.contains("once a host has a disk") })
            #expect(management.notices.contains { $0.contains("one copy of everything") })
            #expect(try await fixture.grant(fixture.project.requireID()).status == .conflict)

            try await fixture.addDisk("disk-a", to: host)
            let desired = try #require(try await fixture.desired(host))
            #expect(desired.controller.pool == DesiredCephPool(name: "strato", replicaCount: 1))
            try await fixture.reportController(host, name: "a", osds: osds(["a"]))
            management = try #require(try await fixture.current().management)
            #expect(management.pool?.replicaCount == 1)
            #expect(try await fixture.grant(fixture.project.requireID()).status == .ok)
        }
    }

    @Test("The only copy isn't written off, and a disk that works is emptied only onto another one")
    func onlyCopy() async throws {
        try await withCluster(["a", "b"], copies: 1) { cluster in
            let fixture = cluster.fixture
            try await cluster.report(osds(["a", "b"], down: "b"))
            #expect(try reason(await fixture.send(.DELETE, fixture.path("/osds/1"))).contains("one copy"))
            #expect(try reason(await fixture.send(.DELETE, fixture.path("/osds/1?replace=true"))).contains("one copy"))
            #expect(try reason(await fixture.send(.DELETE, fixture.path("/osds/0"))).contains("no other copy"))
            try await fixture.setOnline(false, agent: cluster.hosts["b"]!)
            let lost = try await fixture.send(.DELETE, fixture.path("/hosts/\(cluster.hosts["b"]!)?lost=true"))
            #expect(try reason(lost).contains("one copy"))

            try await fixture.setOnline(true, agent: cluster.hosts["b"]!)
            try await cluster.report(osds(["a", "b"]))
            #expect(try await fixture.send(.DELETE, fixture.path("/osds/1")).status == .accepted)
        }
    }

    @Test("One copy becomes three when three hosts have room, and not the other way round")
    func moreCopiesThroughAPI() async throws {
        try await withCluster(["a", "b", "c"], copies: 1) { cluster in
            let fixture = cluster.fixture
            func set(_ count: Int, token: String? = nil) async throws -> TestingHTTPResponse {
                try await fixture.send(
                    .PUT, fixture.path("/replica-count"), body: UpdateCephReplicaCountRequest(replicaCount: count),
                    token: token)
            }
            let before = try await cluster.desired().generation
            #expect(try await set(2).status == .badRequest)
            #expect(try await set(3, token: fixture.memberToken).status != .accepted)
            try await cluster.report(osds(["a", "b", "c"], down: "c"))
            #expect(try reason(await set(3)).contains("3 hosts"))
            // 1200 in all, and no host holds that much.
            try await cluster.report(osds(["a", "b", "c"], used: 400))
            #expect(try reason(await set(3)).contains("room"))
            #expect(try await cluster.desired().generation == before)

            try await cluster.report(osds(["a", "b", "c"]))
            #expect(try await set(1).status == .accepted)
            #expect(try await cluster.desired().generation == before)
            #expect(try await set(3).status == .accepted)
            let desired = try await cluster.desired()
            #expect(desired.generation == before + 1)
            #expect(desired.controller.pool.replicaCount == 3)
            #expect(try await cluster.management().replicaCount == 3)

            // Until all copies are there, any disk may hold the only one.
            var management = try await cluster.management()
            #expect(management.notices.contains { $0.contains("is making three copies") })
            #expect(try reason(await fixture.send(.DELETE, fixture.path("/osds/2"))).contains("Wait until"))
            let upgrade = UpgradeCephClusterRequest(containerImage: "ceph:v21")
            #expect(try reason(await fixture.send(.PUT, fixture.path("/upgrade"), body: upgrade)).contains("Wait"))
            try await fixture.setOnline(true, agent: cluster.hosts["c"]!)
            let leaving = try await fixture.send(.DELETE, fixture.path("/hosts/\(cluster.hosts["c"]!)"))
            #expect(try reason(leaving).contains("Wait until"))
            try await cluster.report(osds(["a", "b", "c"]))
            management = try await cluster.management()
            #expect(!management.notices.contains { $0.contains("cop") })
            #expect(try reason(await set(1)).contains("fewer"))
        }
    }

    @Test("A host or disk that breaks while Ceph makes copies can be given up")
    func lossWhileCopying() async throws {
        try await withCluster(["a", "b", "c"], copies: 1) { cluster in
            let fixture = cluster.fixture
            try await cluster.report(osds(["a", "b", "c"]))
            let raise = UpdateCephReplicaCountRequest(replicaCount: 3)
            #expect(try await fixture.send(.PUT, fixture.path("/replica-count"), body: raise).status == .accepted)
            // It can't be done with it while a monitor is missing.
            let before = try await cluster.desired().generation - 1
            try await cluster.report(osds(["a", "b", "c"], down: "b")) {
                $0.observedGeneration = before
                $0.phase = "starting monitors"
            }
            #expect(try reason(await fixture.send(.DELETE, fixture.path("/osds/0"))).contains("Wait until"))
            #expect(try await fixture.send(.DELETE, fixture.path("/osds/1")).status == .accepted)
            try await fixture.setOnline(false, agent: cluster.hosts["c"]!)
            let lost = try await fixture.send(.DELETE, fixture.path("/hosts/\(cluster.hosts["c"]!)?lost=true"))
            #expect(lost.status == .accepted)
        }
    }

    @Test("A plan from before there was a choice keeps three copies")
    func olderPlan() throws {
        let plan = try JSONDecoder().decode(
            CephClusterPlan.self, from: Data(#"{"hosts": [], "hasPool": true, "clients": []}"#.utf8))
        #expect(plan.replicaCount == 3)
    }

    @Test("An upgrade shows how far it is, and the cluster keeps the new image once it is done")
    func upgrade() async throws {
        try await withCluster { cluster in
            let fixture = cluster.fixture
            let image = "quay.io/ceph/ceph:v20.2.7"
            let body = UpgradeCephClusterRequest(containerImage: image)
            #expect(try await fixture.send(.PUT, fixture.path("/upgrade"), body: body).status == .accepted)
            let wanted = try await cluster.desired().controller
            #expect(wanted.upgrade.image == image)
            #expect(wanted.containerImage == ManagedCephCluster.defaultImage)

            try await cluster.report(osds()) {
                $0.controller.version = "20.2.6, 20.2.7"
                $0.controller.upgrade = ObservedCephUpgrade(
                    attempt: wanted.upgrade.attempt, isDone: false, progress: "3/9 daemons upgraded",
                    error: "UPGRADE_FAILED_PULL")
            }
            var management = try await cluster.management()
            #expect(management.upgrade?.progress == "3/9 daemons upgraded")
            #expect(management.upgrade?.error == "UPGRADE_FAILED_PULL")
            #expect(management.version == "20.2.6, 20.2.7")
            #expect(try reason(try await fixture.send(.DELETE, fixture.path("/osds/3"))).contains("being upgraded"))

            // Asking again is a new attempt, and what the old one said is over.
            #expect(try await fixture.send(.PUT, fixture.path("/upgrade"), body: body).status == .accepted)
            let again = try await cluster.desired().controller.upgrade
            #expect(again.attempt > wanted.upgrade.attempt)
            #expect(try await cluster.management().upgrade?.error == nil)
            try await cluster.report(osds()) {
                $0.controller.upgrade = ObservedCephUpgrade(attempt: wanted.upgrade.attempt, isDone: true)
            }
            #expect(try await cluster.management().upgrade != nil)

            try await cluster.report(osds()) {
                $0.controller.upgrade = ObservedCephUpgrade(attempt: again.attempt, isDone: true)
            }
            management = try await cluster.management()
            #expect(management.upgrade == nil)
            #expect(management.containerImage == image)
            #expect(try await cluster.desired().controller.optionalUpgrade == nil)
            #expect(try await fixture.send(.PUT, fixture.path("/upgrade"), body: body).status == .conflict)
        }
    }

    @Test("An upgrade can be stopped, and doesn't start while something is leaving")
    func upgradeStops() async throws {
        try await withCluster { cluster in
            let fixture = cluster.fixture
            let body = UpgradeCephClusterRequest(containerImage: "quay.io/ceph/ceph:v20.2.7")
            let started = try await fixture.send(.PUT, fixture.path("/upgrade"), body: body)
            #expect(started.status == .accepted)
            #expect(try await fixture.send(.DELETE, fixture.path("/upgrade")).status == .accepted)
            #expect(try await cluster.desired().controller.optionalUpgrade == nil)
            #expect(try await cluster.management().containerImage == ManagedCephCluster.defaultImage)

            #expect(try await fixture.send(.DELETE, fixture.path("/osds/3")).status == .accepted)
            #expect(try await fixture.send(.PUT, fixture.path("/upgrade"), body: body).status == .conflict)
            let bad = UpgradeCephClusterRequest(containerImage: "--rm")
            #expect(try await fixture.send(.PUT, fixture.path("/upgrade"), body: bad).status == .badRequest)
        }
    }

    @Test("The change stays open for as long as the controller says that it works on it")
    func deadline() async throws {
        try await withCluster { cluster in
            let fixture = cluster.fixture
            #expect(try await fixture.send(.DELETE, fixture.path("/osds/3")).status == .accepted)
            let row = try #require(try await CephCluster.query(on: fixture.app.db).first())
            row.convergenceDeadline = Date().addingTimeInterval(5)
            try await row.save(on: fixture.app.db)
            let generation = row.generation
            try await cluster.report(osds()) {
                $0.observedGeneration = generation - 1
                $0.phase = "Moving data off OSD 3"
            }
            let later = try #require(try await CephCluster.query(on: fixture.app.db).first()?.convergenceDeadline)
            #expect(later.timeIntervalSinceNow > 60)
        }
    }
}

@Suite("Room for the data of disks that leave a Ceph cluster")
struct CephClusterRoomTests {
    private func contents(_ hosts: [[Int64]], used: Int64) -> CephClusterContents {
        var id = 0
        var osds: [CephClusterContents.OSD] = []
        for (index, disks) in hosts.enumerated() {
            for capacity in disks {
                osds.append(
                    CephClusterContents.OSD(
                        id: id, agentID: nil, hostname: "h\(index)", devicePath: nil, isUp: true, isIn: true,
                        capacityBytes: capacity, usedBytes: used))
                id += 1
            }
        }
        return CephClusterContents(osds: osds, pool: nil, clients: [])
    }

    private let pooled = CephClusterPlan(hasPool: true)

    @Test("A second disk of the same host takes over what the first one held")
    func sameHost() {
        let cluster = contents([[1000, 1000], [1000, 1000], [1000, 1000]], used: 400)
        #expect(cluster.hasRoom(without: [0], for: pooled))
        #expect(
            !contents([[1000, 1000], [1000, 1000], [1000, 1000]], used: 430).hasRoom(without: [0], for: pooled))
    }

    @Test("A large host can't hold two copies of the same data")
    func largeHost() {
        // 1500 used. Each host holds at most 500 of it, and the small one only 425.
        let cluster = contents([[500], [9000], [9000]], used: 500)
        #expect(!cluster.hasRoom(without: [], for: pooled))
        #expect(contents([[600], [9000], [9000]], used: 500).hasRoom(without: [], for: pooled))
    }

    @Test("More copies need a host for each, with room for all data")
    func moreCopies() {
        let single = CephClusterPlan(replicaCount: 1, hasPool: true)
        // 600 used, all of it once.
        let cluster = contents([[1000], [1000], [1000]], used: 200)
        #expect(cluster.hasRoom(without: [], for: single, copies: 3))
        #expect(cluster.hasRoom(without: [0], for: single))
        #expect(!contents([[1000], [1000], [600]], used: 200).hasRoom(without: [], for: single, copies: 3))
        #expect(!contents([[1000], [1000]], used: 200).hasRoom(without: [], for: single, copies: 3))
        #expect(!contents([[1000]], used: 200).hasRoom(without: [0], for: single))
    }

    @Test("A host can't hold two parts of a split object")
    func splitObjects() {
        var split = pooled
        split.objectLayout = .erasure42
        // 3200 used, so each of six hosts has to take 533.
        let cluster = contents([[400], [1000], [1000], [1000], [1000], [1000], [1000], [1000]], used: 400)
        #expect(cluster.hasRoom(without: [7], for: split))
        #expect(!cluster.hasRoom(without: [6, 7], for: split))
        #expect(cluster.hasRoom(without: [6, 7], for: pooled))
        #expect(!cluster.hasRoom(without: [5, 6, 7], for: split))
    }

    @Test("Without a pool, any disk may go")
    func noPool() {
        #expect(contents([[1000]], used: 0).hasRoom(without: [0], for: CephClusterPlan()))
        #expect(!contents([[1000]], used: 0).hasRoom(without: [0], for: pooled))
    }
}
