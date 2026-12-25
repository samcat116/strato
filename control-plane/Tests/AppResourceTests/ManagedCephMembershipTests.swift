import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("Hosts, disks and projects of a managed Ceph cluster", .serialized, .postgresFixture)
struct ManagedCephMembershipTests {
    private struct ErrorBody: Content { let reason: String }

    /// Three hosts of a cluster, each with a marked disk that Ceph has taken.
    private func withThreeHosts(
        _ test: (ManagedCephFixture, _ hosts: [String: UUID], _ controller: UUID) async throws -> Void
    ) async throws {
        try await withManagedCephFixture { fixture in
            var hosts: [String: UUID] = [:]
            for name in ["a", "b", "c"] { hosts[name] = try await fixture.addAgent(name) }
            let controller = try await fixture.createWithMembers(hosts)
            for (name, agent) in hosts { try await fixture.addDisk("disk-\(name)", to: agent) }
            try await fixture.reportController(controller, name: "a", osds: osds())
            try await test(fixture, hosts, controller)
        }
    }

    private func osds(down: String? = nil) -> [ObservedCephOsd] {
        ["a", "b", "c"].enumerated().map { (index: Int, name: String) in
            ObservedCephOsd(
                id: Int64(index), hostname: name, devicePath: "/dev/sdb", deviceId: "QEMU_disk-\(name)",
                isUp: name != down, isIn: true, capacityBytes: 1000, usedBytes: 10)
        }
    }

    // MARK: Hosts and disks

    @Test("Hosts join once they let the orchestrator in, and the third one brings two more monitors")
    func joining() async throws {
        try await withManagedCephFixture { fixture in
            let controller = try await fixture.addAgent("a")
            let others = [try await fixture.addAgent("b"), try await fixture.addAgent("c")]
            _ = try await fixture.create(controller: controller)
            try await fixture.reportController(controller, name: "a")
            var hosts = try #require(try await fixture.desired(controller)).controller.hosts.values
            #expect(hosts.map(\.hostname) == ["a"])
            #expect(hosts.first?.runsMonitor == true)

            try await fixture.reportMember(others[0], name: "b")
            hosts = try #require(try await fixture.desired(controller)).controller.hosts.values
            #expect(hosts.map(\.hostname) == ["a", "b"])
            #expect(hosts.map(\.runsMonitor) == [true, false])

            try await fixture.reportMember(others[1], name: "c")
            let desired = try #require(try await fixture.desired(controller))
            #expect(desired.controller.hosts.values.map(\.runsMonitor) == [true, true, true])
            #expect(desired.controller.optionalPool == nil)

            // The same news again changes nothing.
            try await fixture.reportMember(others[1], name: "c")
            #expect(try await fixture.desired(controller)?.generation == desired.generation)
        }
    }

    @Test("Marked disks go to Ceph, by a name that follows the hardware, and three hosts with one make a pool")
    func disks() async throws {
        try await withManagedCephFixture { fixture in
            let hosts = [
                "a": try await fixture.addAgent("a"), "b": try await fixture.addAgent("b"),
                "c": try await fixture.addAgent("c"),
            ]
            let controller = try await fixture.createWithMembers(hosts)
            try await fixture.addDisk("one", to: hosts["a"]!)
            try await fixture.addDisk("other", to: hosts["a"]!, path: "/dev/sdc", mark: false)
            try await fixture.addDisk("two", to: hosts["b"]!)
            var desired = try #require(try await fixture.desired(controller)).controller
            #expect(
                desired.hosts.values.map(\.devicePaths.values) == [
                    ["/dev/disk/by-id/one"], ["/dev/disk/by-id/two"], [],
                ])
            #expect(desired.optionalPool == nil)
            #expect(try await fixture.current().management?.notices.contains { $0.contains("three hosts") } == true)
            #expect(try await fixture.grant(fixture.project.requireID()).status == .conflict)

            try await fixture.addDisk("three", to: hosts["c"]!)
            desired = try #require(try await fixture.desired(controller)).controller
            #expect(desired.pool == DesiredCephPool(name: "strato", replicaCount: 3))
        }
    }

    @Test("The cluster shows which disk each daemon uses, and a disk in use can't be taken back")
    func diskStates() async throws {
        try await withThreeHosts { fixture, hosts, controller in
            let management = try #require(try await fixture.current().management)
            #expect(management.conditions.converged)
            #expect(management.pool?.availableBytes == 90)
            #expect(management.hosts.map(\.isMember) == [true, true, true])
            #expect(management.hosts.flatMap(\.disks).map(\.osdId) == [0, 1, 2])
            #expect(management.hosts.flatMap(\.disks).allSatisfy { $0.state == .up && $0.deviceId != nil })

            let disk = try #require(management.hosts[1].disks.first?.deviceId)
            #expect(try await fixture.setEligible(false, disk: disk).status == .conflict)

            // The disk breaks, and another one gets its name.
            let row = try #require(try await StorageDevice.find(disk, on: fixture.app.db))
            row.present = false
            try await row.save(on: fixture.app.db)
            let successor = try await fixture.addDisk("new", to: hosts["b"]!, mark: false)
            try await fixture.reportController(controller, name: "a", osds: osds(down: "b"))
            let host = try #require(try await fixture.current().management?.hosts[1])
            #expect(host.disks.map(\.deviceId) == [disk])
            #expect(host.disks.map(\.state) == [.down])
            #expect(try await StorageDevice.find(successor, on: fixture.app.db)?.osdId == nil)
        }
    }

    @Test("An OSD is matched to the disk with exactly its serial number, and keeps it when Ceph can't tell")
    func matchingDisks() async throws {
        try await withThreeHosts { fixture, hosts, controller in
            let agent = try #require(hosts["b"])
            for serial in ["123", "ABC_123"] { try await fixture.addDisk(serial, to: agent, path: "/dev/sd\(serial)") }
            func disk(of osd: Int) async throws -> String? {
                try await StorageDevice.query(on: fixture.app.db).filter(\.$osdId == osd).all()
                    .map { $0.serial ?? "" }.joined(separator: ",")
            }
            var observed = ObservedCephOsd(
                id: 7, hostname: "b", deviceId: "Model_ABC_123", isUp: true, isIn: true, capacityBytes: 1, usedBytes: 0)
            try await fixture.reportController(controller, name: "a", osds: osds() + [observed])
            #expect(try await disk(of: 7) == "ABC_123")

            observed = ObservedCephOsd(id: 7, isUp: false, isIn: true, capacityBytes: 1, usedBytes: 0)
            try await fixture.reportController(controller, name: "a", osds: osds() + [observed])
            #expect(try await disk(of: 7) == "ABC_123")
            try await fixture.reportController(controller, name: "a", osds: osds())
            #expect(try await disk(of: 7) == "")

            observed = ObservedCephOsd(
                id: 7, hostname: "b", deviceId: "ModelX123", isUp: false, isIn: true, capacityBytes: 1, usedBytes: 0)
            try await fixture.reportController(controller, name: "a", osds: osds() + [observed])
            #expect(try await disk(of: 7) == "")
        }
    }

    @Test("A host stays in the cluster when it is offline, and one with a name that is taken can't join")
    func offlineAndDuplicate() async throws {
        try await withThreeHosts { fixture, hosts, controller in
            let before = try #require(try await fixture.desired(controller))
            let row = try #require(try await Agent.find(hosts["c"], on: fixture.app.db))
            row.lastHeartbeat = Date().addingTimeInterval(-600)
            try await row.save(on: fixture.app.db)
            try await fixture.reportController(controller, name: "a", osds: osds())
            #expect(try await fixture.desired(controller)?.controller.hosts == before.controller.hosts)

            let twin = try await fixture.addAgent("twin")
            try await fixture.reportMember(twin, name: "b")
            #expect(try await fixture.desired(controller)?.controller.hosts.values.count == 3)
            let issue = try await fixture.current().management?.hosts.first { $0.agentId == twin }?.issue
            #expect(issue?.contains("also named b") == true)
        }
    }

    @Test("After the cluster exists, only a host with a monitor takes over, and nothing starts over")
    func takeOver() async throws {
        try await withThreeHosts { fixture, hosts, controller in
            let fourth = try await fixture.addAgent("d")
            try await fixture.reportMember(fourth, name: "d")
            try await fixture.reportController(controller, name: "a", osds: osds())
            let before = try #require(try await fixture.desired(controller))
            func move(to agent: UUID) async throws -> HTTPStatus {
                try await fixture.send(
                    .PUT, fixture.path("/storage-controller"),
                    body: UpdateStorageControllerRequest(storageControllerAgentId: agent)
                ).status
            }
            #expect(try await move(to: fourth) == .conflict)
            #expect(try await move(to: hosts["b"]!) == .ok)
            let after = try #require(try await fixture.desired(hosts["b"]!))
            #expect(after.fsid == before.fsid)
            #expect(after.hasController)
            #expect(!after.controller.needsBootstrap)
            #expect(try await fixture.desired(controller)?.hasController == false)
            #expect(try await fixture.current().management?.conditions.converged == false)
            try await fixture.reportController(hosts["b"]!, name: "b", osds: osds())
            #expect(try await fixture.current().management?.conditions.converged == true)
        }
    }

    @Test("An agent that starts again doesn't make a finished change look open")
    func restart() async throws {
        try await withThreeHosts { fixture, _, controller in
            try await fixture.reportController(controller, name: "a", osds: osds(), generation: 0)
            #expect(try await fixture.current().management?.conditions.converged == true)
        }
    }

    // MARK: Projects

    @Test("A project gets an identity of its own, and its pool opens once the cluster knows it")
    func projectAccess() async throws {
        try await withThreeHosts { fixture, _, controller in
            let project = try fixture.project.requireID()
            let namespace = project.uuidString.lowercased()
            let access = try await fixture.grant(project, name: "Shop").content.decode(CephProjectAccessResponse.self)
            #expect(access.clientName.hasPrefix("client.strato-"))
            #expect(!access.isReady)
            #expect(access.storagePool.name == "Shop")
            #expect(access.storagePool.cephPoolName == "strato")
            #expect(access.storagePool.cephNamespace == namespace)

            func capacity() async throws -> CephCapacityAssessment? {
                let pool = try #require(try await StoragePool.find(access.storagePool.id, on: fixture.app.db))
                return try await CephCapacityAdmission.assess(pool: pool, on: fixture.app.db)
            }
            #expect(try await capacity()?.state == .preparing)
            #expect(try await capacity()?.acceptsNewStorage == false)

            let desired = try #require(try await fixture.desired(controller))
            let client = try #require(desired.controller.clients.values.first)
            #expect(desired.controller.clients.values.count == 1)
            #expect(client.name == access.clientName)
            #expect(client.namespace == namespace)
            let key = try #require(Data(base64Encoded: client.key))
            // Ceph's form of a key for AES-128.
            #expect(key.count == 28)
            #expect(key.prefix(2) == Data([1, 0]))
            #expect(key.dropFirst(10).prefix(2) == Data([16, 0]))

            // Another disk that isn't ready must not hold the project up.
            try await fixture.reportController(controller, name: "a", osds: osds(), generation: 1)
            #expect(try await capacity()?.state != .preparing)
            let path = try fixture.path("/projects/\(project)")
            let ready = try await fixture.send(.GET, path).content.decode(CephProjectAccessResponse.self)
            #expect(ready.isReady)

            // Again, with another name for the pool: the identity stays.
            #expect(try await fixture.grant(project, name: "Shop 2").status == .ok)
            #expect(try await fixture.desired(controller)?.controller.clients == desired.controller.clients)

            #expect(try await fixture.send(.DELETE, path).status == .noContent)
            #expect(try await fixture.desired(controller)?.controller.clients.values.isEmpty == true)
            #expect(try await fixture.grant(project).content.decode(CephProjectAccessResponse.self).isReady == false)
            let next = try #require(try await fixture.desired(controller)?.controller.clients.values.first)
            #expect(next.key != client.key)

            // A late report about the first identity doesn't open the second one's pool.
            try await fixture.reportController(controller, name: "a", osds: osds(), clients: [client.name])
            #expect(try await fixture.send(.GET, path).content.decode(CephProjectAccessResponse.self).isReady == false)
            try await fixture.reportController(controller, name: "a", osds: osds(), clients: [next.name])
            #expect(try await fixture.send(.GET, path).content.decode(CephProjectAccessResponse.self).isReady)
        }
    }

    @Test("A cluster isn't forgotten while Ceph still knows an identity that is to go")
    func forgettingAfterAccess() async throws {
        try await withThreeHosts { fixture, _, controller in
            let project = try fixture.project.requireID()
            #expect(try await fixture.grant(project).status == .ok)
            try await fixture.reportController(controller, name: "a", osds: osds())
            #expect(try await fixture.send(.DELETE, fixture.path("/projects/\(project)")).status == .noContent)
            let forget = try fixture.path("?leaveRunning=true")
            #expect(try await fixture.send(.DELETE, forget).status == .conflict)

            // Nobody could take it away without a controller.
            let row = try #require(try await Agent.find(controller, on: fixture.app.db))
            row.lastHeartbeat = Date().addingTimeInterval(-600)
            try await row.save(on: fixture.app.db)
            let cluster = try #require(try await CephCluster.query(on: fixture.app.db).first())
            try await ManagedCephCluster.requireNoAccessRemoval(in: cluster, on: fixture.app.db)
            row.lastHeartbeat = Date()
            try await row.save(on: fixture.app.db)

            try await fixture.reportController(controller, name: "a", osds: osds(), clients: [])
            #expect(try await fixture.send(.DELETE, forget).status == .noContent)
        }
    }

    @Test("Only someone who manages the site gives access")
    func accessAuthorization() async throws {
        try await withThreeHosts { fixture, _, _ in
            let path = try fixture.path("/projects/\(fixture.project.requireID())/managed")
            let refusal = try await fixture.send(
                .PUT, path, body: GrantManagedCephAccessRequest(), token: fixture.memberToken)
            #expect(refusal.status == .forbidden)
        }
    }

    // MARK: Clusters that Strato doesn't run

    @Test("One agent looks at a connected cluster, and the next one takes over when it is gone")
    func externalCluster() async throws {
        try await withManagedCephFixture { fixture in
            let client = NodeDependencyObservation(
                id: .cephClient, role: .storage, desiredState: .disabled, ownership: .observeOnly,
                supervisorState: .notApplicable, compatibility: .compatible, functionalState: .healthy,
                checkedAt: Date(), affectedCapabilities: [])
            var agents: [UUID] = []
            for name in ["a", "b"] {
                let id = try await fixture.builder.registerAgent(
                    on: fixture.app, named: name, protocolCapabilities: [AgentProtocolCompatibility.cephObserver],
                    dependencyObservations: [client], siteID: fixture.site.requireID())
                agents.append(try #require(UUID(uuidString: id)))
            }
            let secret = StoredSecret(
                purpose: .cephClusterObserverKeyring,
                encryptedValue: try fixture.app.secretsEncryption.encrypt("[client.o]"))
            try await secret.save(on: fixture.app.db)
            try await CephCluster(
                siteID: fixture.site.requireID(), fsid: UUID().uuidString.lowercased(), managed: false,
                monEndpoints: ["v2:10.0.0.9:3300"], clientName: "client.o", keyringSecretRef: secret.requireID()
            ).save(on: fixture.app.db)

            func observer(_ agent: UUID) async throws -> DesiredCephObserver? {
                try await DesiredStateAssembler(app: fixture.app).assemble(agentId: agent.uuidString)
                    .optionalCephObserver
            }
            let desired = try #require(try await observer(agents[0]))
            #expect(desired.keyring == "[client.o]")
            #expect(try await observer(agents[1]) == nil)

            var status = ObservedCephStatus()
            status.health = .ok
            (status.monCount, status.monQuorumCount) = (3, 3)
            (status.osdCount, status.osdUpCount, status.osdInCount) = (3, 3, 3)
            (status.capacityBytes, status.usedBytes) = (100, 90)
            status.checks = .init()
            func report(_ observed: ObservedCephObserver) async throws -> CephClusterResponse {
                let row = try #require(try await Agent.find(agents[0], on: fixture.app.db))
                var report = ObservedStateReport(agentId: agents[0].uuidString, vms: [], resources: row.resources)
                report.cephObserver = observed
                await fixture.app.agentService.applyObservedStateReport(
                    try MessageEnvelope(message: report), fromAgentKey: row.identity.key)
                return try await fixture.current()
            }
            let seen = try await report(ObservedCephObserver(clusterId: desired.clusterID, status: status))
            #expect(seen.health == .ok)
            #expect(seen.capacity.state == .nearFull)
            let failed = try await report(
                ObservedCephObserver(clusterId: desired.clusterID, lastError: "no monitor answers"))
            #expect(failed.health == .unknown)
            #expect(failed.observationError == "no monitor answers")
            #expect(failed.usedBytes == 90)

            let row = try #require(try await Agent.find(agents[0], on: fixture.app.db))
            row.lastHeartbeat = Date().addingTimeInterval(-600)
            try await row.save(on: fixture.app.db)
            #expect(try await observer(agents[1]) != nil)
        }
    }
}

@Suite("Plan of a managed Ceph cluster")
struct CephClusterPlanTests {
    private func member(_ name: String, id: UUID = UUID(), isReady: Bool = true, disks: Int = 0)
        -> CephClusterPlan.Member
    {
        CephClusterPlan.Member(
            agentID: id, name: name, hostname: name, address: "10.0.0.1", network: "10.0.0.0/24", isReady: isReady,
            devicePaths: (0..<disks).map { "/dev/disk/by-id/\(name)-\($0)" })
    }

    private func monitors(_ plan: CephClusterPlan) -> [String] { plan.hosts.filter(\.runsMonitor).map(\.hostname) }

    @Test("Monitors stay where they are when more hosts join or the controller moves to one of them")
    func monitorsStay() {
        let members = ["b", "c", "d", "e"].map { member($0) }
        var plan = CephClusterPlan().updated(with: members, controllerID: members[3].agentID, clients: [])
        #expect(monitors(plan) == ["b", "c", "e"])
        plan = plan.updated(with: [member("a")] + members, controllerID: members[3].agentID, clients: [])
        #expect(monitors(plan) == ["b", "c", "e"])
        plan = plan.updated(with: members, controllerID: members[0].agentID, clients: [])
        #expect(monitors(plan) == ["b", "c", "e"])
        #expect(plan.hosts.count == 4)
    }

    @Test("A host that isn't ready doesn't join, but one that belongs to the cluster stays")
    func readiness() {
        let id = UUID()
        let joined = CephClusterPlan().updated(with: [member("a", id: id)], controllerID: id, clients: [])
        let later = joined.updated(
            with: [member("a", id: id, isReady: false), member("b", isReady: false)], controllerID: id, clients: [])
        #expect(later == joined)
    }

    @Test("The pool stays once three hosts had disks")
    func poolStays() {
        let members = ["a", "b", "c"].map { member($0, disks: 1) }
        let plan = CephClusterPlan().updated(with: members, controllerID: nil, clients: [])
        #expect(plan.hasPool)
        #expect(plan.updated(with: Array(members.prefix(2)), controllerID: nil, clients: []).hasPool)
        #expect(!CephClusterPlan().updated(with: Array(members.prefix(2)), controllerID: nil, clients: []).hasPool)
    }
}
