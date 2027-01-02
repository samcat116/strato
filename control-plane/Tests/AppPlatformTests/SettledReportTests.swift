import AppTestSupport
import Fluent
import Foundation
import SQLKit
import StratoShared
import Testing
import Vapor

@testable import App

/// A report that repeats the one before must not cost a transaction per
/// resource, and leaving resources out must never change what a report does.
@Suite("Settled Report Tests", .serialized, .postgresFixture)
struct SettledReportTests {
    /// Some running VMs on one host, each with a boot volume and an interface in
    /// a security group, plus snapshots of the boot volumes.
    private struct Host {
        struct Guest {
            let vmID: UUID
            let volumeID: UUID
            let snapshotID: UUID
            let interfaceID: UUID
            let mac: String
        }

        let app: Application
        let agentID: String
        let groupID: UUID
        let guests: [Guest]
        static let name = "settled-host"

        func report(_ change: (inout ObservedStateReport) throws -> Void = { _ in }) throws -> ObservedStateReport {
            var report = ObservedStateReport(
                agentId: agentID,
                vms: guests.map {
                    ObservedVMState(
                        vmId: $0.vmID, status: .running, observedGeneration: 1,
                        guestInfo: GuestInfo(
                            qgaAvailable: true, hostname: "guest",
                            interfaces: [
                                GuestNetworkInterface(
                                    name: "eth0", hardwareAddress: $0.mac,
                                    addresses: [GuestIPAddress(family: .ipv4, address: "10.0.0.5", prefixLength: 24)])
                            ]),
                        appliedNetworkInterfaceIds: [$0.interfaceID])
                },
                resources: AgentResources(
                    totalCPU: 16, availableCPU: 8, totalMemory: 1 << 34, availableMemory: 1 << 33,
                    totalDisk: 1 << 40, availableDisk: 1 << 39),
                volumes: guests.map {
                    ObservedVolumeState(
                        volumeId: $0.volumeID, present: true,
                        attachment: .file(path: "/var/lib/strato/volumes/test/volume.qcow2", format: .qcow2),
                        sizeBytes: 10 << 30, attachedVMId: $0.vmID, observedGeneration: 1, ioLimits: VolumeIOLimits())
                },
                snapshots: guests.map {
                    ObservedSnapshotState(
                        snapshotId: $0.snapshotID, kind: .volumeSnapshot, parentId: $0.volumeID, present: true,
                        observedGeneration: 1)
                },
                portMemberships: guests.map {
                    ObservedPortMembershipState(
                        interfaceId: $0.interfaceID, portName: "vm-\($0.vmID.uuidString)",
                        securityGroupIds: [groupID], status: .active)
                })
            try change(&report)
            return report
        }

        func send(_ change: (inout ObservedStateReport) throws -> Void = { _ in }) async throws {
            await app.agentService.applyObservedStateReport(
                try MessageEnvelope(message: try report(change)),
                fromAgentKey: AgentIdentity(trustDomain: "strato.local", name: Self.name).key)
        }

        /// Sends the same report until everything in it counts as settled.
        func settle() async throws {
            for _ in 0..<3 { try await send() }
        }

        /// Writes change a row's `xmin`, locks its `xmax`.
        func traces(
            _ tables: [String] = ["vms", "volumes", "volume_replicas", "volume_snapshots", "vm_network_interfaces"]
        ) async throws -> [String: String] {
            struct Row: Decodable {
                let id: UUID
                let trace: String
            }
            var traces: [String: String] = [:]
            for table in tables {
                let rows = try await app.db.requireSQL().raw(
                    "SELECT id, xmin::text || '/' || xmax::text AS trace FROM \(ident: table)"
                ).all(decoding: Row.self)
                for row in rows { traces["\(table) \(row.id)"] = row.trace }
            }
            return traces
        }

        func vm(_ index: Int = 0) async throws -> VM {
            try #require(try await VM.find(guests[index].vmID, on: app.db))
        }

        func settledKeys() async -> Set<SettledObservations.Key> {
            let key = AgentIdentity(trustDomain: "strato.local", name: Self.name).key
            return Set((await app.agentService.settledObservations[key])?.entries.keys.map { $0 } ?? [])
        }
    }

    private func withHost(guests count: Int = 3, _ test: (Host) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "settled", email: "settled@example.com", isSystemAdmin: false)
            let org = try await builder.createOrganization(name: "Settled Org")
            let project = try await builder.createProject(name: "Settled", description: "", organization: org)
            let network = try await builder.createNetwork(project: project)
            let group = try await SecurityGroupService.ensureDefaultGroup(
                projectID: try project.requireID(), on: app.db)
            let agentID = try await builder.registerAgent(on: app, named: Host.name)
            var guests: [Host.Guest] = []
            for index in 0..<count {
                let vm = try await builder.createVM(name: "guest-\(index)", project: project)
                vm.hypervisorId = agentID
                vm.guestAgentEnabled = true
                vm.setFixtureDesiredStatus(.running)
                try await vm.save(on: app.db)
                let volume = try await builder.createVolume(
                    name: "boot-\(index)", project: project, volumeType: .boot, status: .attached, generation: 1,
                    vmID: try vm.requireID(), deviceName: "disk0", bootOrder: 0, attachedAgentID: agentID,
                    createdBy: user)
                try await placeVolume(volume, on: agentID, using: app.db)
                let snapshot = VolumeSnapshot(
                    name: "snapshot-\(index)", description: "", volumeID: try volume.requireID(),
                    projectID: try project.requireID(), environment: "development", size: 1 << 30,
                    agentId: agentID, createdByID: try user.requireID())
                try await snapshot.save(on: app.db)
                let mac = String(format: "52:54:00:00:00:%02x", index)
                let nic = VMNetworkInterface(
                    vmID: try vm.requireID(), logicalNetworkID: try network.requireID(), macAddress: mac,
                    deviceName: "net0", orderIndex: 0)
                try await nic.save(on: app.db)
                try await VMInterfaceSecurityGroup(
                    interfaceID: try nic.requireID(), securityGroupID: try group.requireID()
                ).save(on: app.db)
                guests.append(
                    .init(
                        vmID: try vm.requireID(), volumeID: try volume.requireID(),
                        snapshotID: try snapshot.requireID(), interfaceID: try nic.requireID(), mac: mac))
            }
            try await test(
                Host(app: app, agentID: agentID, groupID: try group.requireID(), guests: guests))
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private func telemetry(_ bytes: Int64) -> WorkloadResourceTelemetry {
        WorkloadResourceTelemetry(
            sampledAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(bytes)), health: .healthy,
            cgroupV2: .available, memoryCurrentBytes: .available(bytes),
            memoryEvents: WorkloadMemoryEventsTelemetry(
                availability: .available, low: 0, high: 0, max: 0, oom: 0, oomKill: 0, oomGroupKill: 0),
            memoryPressure: .unavailable, cpuPressure: .unavailable, ioPressure: .unavailable,
            cpuUsageMicroseconds: .available(bytes), cpuThrottledMicroseconds: .available(0),
            cpuThrottledPeriodsTotal: .available(0), guestStealMicroseconds: .unavailable)
    }

    // MARK: - What a repeated report costs

    @Test("A report that repeats the last one writes and locks nothing")
    func repeatedReportLeavesRowsAlone() async throws {
        try await withHost { host in
            try await host.settle()
            #expect(try await host.vm().status == .running)
            #expect(try await host.vm().conditions.converged)
            #expect(await host.settledKeys().count == 9)

            let before = try await host.traces()
            try await host.send()
            #expect(try await host.traces() == before)
        }
    }

    @Test("A repeated report runs the same number of queries for 2 VMs and for 12")
    func queryCountDoesNotGrow() async throws {
        func queries(guests: Int) async throws -> Int {
            var count = 0
            try await withHost(guests: guests) { host in
                let history = QueryHistory()
                let db = try #require(
                    host.app.databases.database(
                        .psql, logger: host.app.logger, on: host.app.eventLoopGroup.next(), history: history))
                var settled = SettledObservations()
                for bytes in Int64(1)...4 {
                    let memory = ReportMemory(
                        settled, versions: try await InventoryVersions.read(onAgent: host.agentID, on: db))
                    let start = history.queries.count
                    // New telemetry each time, as from a real host.
                    let report = try host.report { report in
                        for index in report.vms.values.indices {
                            report.vms.values[index].resourceTelemetry = telemetry(bytes)
                        }
                    }
                    try await host.app.observedStateApplier.apply(
                        report, at: ClusterInstant.testing(Date()), remembering: memory, on: db)
                    settled = memory.settled
                    count = history.queries.count - start
                }
            }
            return count
        }
        let few = try await queries(guests: 2)
        let many = try await queries(guests: 12)
        #expect(few == many)
    }

    @Test("New telemetry of settled VMs is stored without touching anything else of them")
    func telemetryIsStored() async throws {
        try await withHost { host in
            try await host.settle()
            let before = try await host.vm()
            let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)
            let change: (inout ObservedStateReport) -> Void = { report in
                report.vms.values[0].resourceTelemetry = telemetry(4_096)
                report.vms.values[0].guestAgentObservation = GuestAgentObservation(
                    reachable: true, checkedAt: checkedAt)
                report.vms.values[1].memoryStats = VMMemoryStats(
                    totalBytes: 2_048, availableBytes: 1_024, balloonActualBytes: 512)
            }
            // Telemetry that appears for the first time goes the ordinary way.
            try await host.send(change)
            try await host.send { report in
                change(&report)
                report.vms.values[0].resourceTelemetry = telemetry(8_192)
                report.vms.values[0].guestAgentObservation = GuestAgentObservation(
                    reachable: false, checkedAt: checkedAt.addingTimeInterval(30))
                report.vms.values[1].memoryStats = VMMemoryStats(totalBytes: 4_096, availableBytes: 3_072)
            }

            let first = try await host.vm(0)
            #expect(first.resourceTelemetry == telemetry(8_192))
            #expect(first.resourceTelemetryReceivedAt != nil)
            #expect(first.guestAgentObservation?.reachable == false)
            #expect(first.generation == before.generation && first.status == before.status)
            let second = try await host.vm(1)
            #expect(second.guestMemoryTotalBytes == 4_096)
            #expect(second.guestMemoryAvailableBytes == 3_072)
            #expect(second.guestMemoryBalloonActualBytes == nil)
            #expect(second.guestMemoryStatsAt != nil)
            #expect(second.resourceTelemetry == nil)
            #expect(await host.settledKeys().count == 9)
        }
    }

    @Test("A settled VM that someone has locked is left out and written by the next report")
    func lockedVMIsSkipped() async throws {
        try await withHost { host in
            let report: @Sendable (Int64) -> @Sendable (inout ObservedStateReport) -> Void = { bytes in
                { report in
                    for index in report.vms.values.indices {
                        report.vms.values[index].resourceTelemetry = telemetry(bytes)
                    }
                }
            }
            for _ in 0..<3 { try await host.send(report(1)) }
            try #require(await host.settledKeys().count == 9)
            let locked = host.guests[0].vmID
            try await host.app.db.transaction { tx in
                // A report that waits for the lock would wait for this transaction.
                try await tx.requireSQL().raw("SET LOCAL idle_in_transaction_session_timeout = '20s'").run()
                try await tx.requireSQL().raw("SELECT id FROM vms WHERE id = \(bind: locked) FOR UPDATE").run()
                try await host.send(report(2))
            }
            #expect(try await host.vm(0).resourceTelemetry == telemetry(1))
            #expect(try await host.vm(1).resourceTelemetry == telemetry(2))
            #expect(await !host.settledKeys().contains(.init(kind: .vm, id: locked)))

            try await host.send(report(2))
            #expect(try await host.vm(0).resourceTelemetry == telemetry(2))
            #expect(await host.settledKeys().contains(.init(kind: .vm, id: locked)))
        }
    }

    // MARK: - What still goes the ordinary way

    @Test("A VM that changes in the report is applied, the others stay untouched")
    func changedObservationIsApplied() async throws {
        try await withHost { host in
            try await host.settle()
            let before = try await host.traces(["vms"])
            try await host.send { $0.vms.values[0].status = .paused }
            #expect(try await host.vm().status == .paused)
            let changed = try await host.traces(["vms"]).filter { before[$0.key] != $0.value }
            #expect(changed.keys.map { $0 } == ["vms \(host.guests[0].vmID)"])
        }
    }

    @Test("A VM that the report leaves out is noticed")
    func missingVMIsNoticed() async throws {
        try await withHost(guests: 12) { host in
            try await host.settle()
            try await host.send { report in
                report.vms.values.removeFirst()
                report.volumes.values.removeFirst()
            }
            #expect(try await !host.vm(0).conditions.converged)
            #expect(try await host.vm(1).conditions.converged)
            #expect(await !host.settledKeys().contains(.init(kind: .vm, id: host.guests[0].vmID)))
        }
    }

    @Test("A new generation is judged again although the host repeats its report")
    func newGenerationIsJudged() async throws {
        try await withHost { host in
            try await host.settle()
            let vm = try await host.vm()
            vm.setFixtureDesiredStatus(.shutdown)
            vm.extendConvergenceDeadline(by: 600)
            try await vm.save(on: host.app.db)

            try await host.send()
            #expect(try await !host.vm().conditions.converged)
            #expect(await !host.settledKeys().contains(.init(kind: .vm, id: host.guests[0].vmID)))

            let generation = vm.generation
            #expect(generation > 1)
            try await host.send { report in
                report.vms.values[0].status = .shutdown
                report.vms.values[0].observedGeneration = generation
            }
            #expect(try await host.vm().status == .shutdown)
            #expect(try await host.vm().conditions.converged)
        }
    }

    @Test(
        "A row that was changed behind a settled observation is corrected by the same report",
        arguments: [
            "UPDATE vms SET status = 'Shutdown'",
            "UPDATE volumes SET observed_size_bytes = 1",
            "DELETE FROM vm_interface_observed_addresses",
            "UPDATE vm_network_interfaces SET security_group_status = 'pending'",
            "UPDATE volume_snapshots SET observed_generation = 0, status = 'creating'",
        ])
    func changedRowIsCorrected(change: String) async throws {
        try await withHost { host in
            func facts() async throws -> [String] {
                struct Row: Decodable { let fact: String }
                return try await host.app.db.requireSQL().raw(
                    """
                    SELECT 'vm ' || id || ' ' || status AS fact FROM vms
                    UNION ALL SELECT 'volume ' || id || ' ' || COALESCE(observed_size_bytes, 0) FROM volumes
                    UNION ALL SELECT 'address ' || interface_id || ' ' || address FROM vm_interface_observed_addresses
                    UNION ALL SELECT 'group ' || id || ' ' || security_group_status FROM vm_network_interfaces
                    UNION ALL SELECT 'snapshot ' || id || ' ' || status || observed_generation FROM volume_snapshots
                    ORDER BY 1
                    """
                ).all(decoding: Row.self).map(\.fact)
            }
            try await host.settle()
            let before = try await facts()
            try await host.app.db.requireSQL().raw("\(unsafeRaw: change)").run()
            #expect(try await facts() != before)
            try await host.send()
            #expect(try await facts() == before)
        }
    }

    @Test("A VM is judged by its boot volume, also when only the volume changed")
    func bootVolumeChangeReachesVM() async throws {
        try await withHost { host in
            try await host.settle()
            let memory = ReportMemory(
                try #require(
                    await host.app.agentService.settledObservations[
                        AgentIdentity(trustDomain: "strato.local", name: Host.name).key]),
                versions: try await InventoryVersions.read(onAgent: host.agentID, on: host.app.db))
            let report = try host.report { $0.volumes.values[1].sizeBytes = 11 << 30 }
            let reported = Dictionary(
                uniqueKeysWithValues: try report.vms.values.map { (try UUID(protocolString: $0.vmID), $0) })
            let due = try memory.due(in: report, reportedVMs: reported)
            #expect(due.volumes == [host.guests[1].volumeID])
            #expect(due.vms == [host.guests[1].vmID])
            #expect(Set(due.settledVMs) == [host.guests[0].vmID, host.guests[2].vmID])
        }
    }

    @Test("A VM that moved to another host isn't written by reports of the first")
    func movedVMIsLeftAlone() async throws {
        try await withHost { host in
            try await host.settle()
            let builder = TestDataBuilder(db: host.app.db)
            let other = try await builder.registerAgent(on: host.app, named: "other-host")
            let vm = try await host.vm()
            vm.hypervisorId = other
            try await vm.save(on: host.app.db)
            let before = try await host.traces(["vms"])
            try await host.send { $0.vms.values[0].resourceTelemetry = telemetry(1) }
            #expect(try await host.traces(["vms"]) == before)
            #expect(try await host.vm().resourceTelemetry == nil)
        }
    }

    @Test("A VM with an error or a step in progress is never settled")
    func unsettledVMIsAppliedEachTime() async throws {
        try await withHost { host in
            for _ in 0..<3 {
                try await host.send { report in
                    report.vms.values[0].lastError = "no space left"
                    report.vms.values[0].failedGeneration = 1
                    report.vms.values[1].convergencePhase = "booting"
                }
            }
            let settled = await host.settledKeys()
            #expect(!settled.contains(.init(kind: .vm, id: host.guests[0].vmID)))
            #expect(!settled.contains(.init(kind: .vm, id: host.guests[1].vmID)))
            #expect(settled.contains(.init(kind: .vm, id: host.guests[2].vmID)))
        }
    }

    @Test("A host whose inventory vanished is refused also when everything was settled")
    func lostInventoryIsRefused() async throws {
        try await withHost(guests: 12) { host in
            try await host.settle()
            let before = try await host.traces()
            try await host.send { report in
                report.vms.values = []
                report.volumes.values = []
                report.snapshots.values = []
            }
            #expect(try await host.traces() == before)
        }
    }

    @Test("The versions and the I/O limits cover the same volumes as the reconciliation")
    func shortReadsCoverPlacedVolumes() async throws {
        try await withHost { host in
            let limited = try #require(try await Volume.find(host.guests[0].volumeID, on: host.app.db))
            limited.iopsTotal = 500
            try await limited.save(on: host.app.db)
            let faulted = try #require(
                try await VolumeReplica.query(on: host.app.db)
                    .filter(\.$volume.$id == host.guests[1].volumeID).first())
            faulted.state = .faulted
            try await faulted.save(on: host.app.db)

            let limits = try await VolumeService.ioLimits(onAgent: host.agentID, on: host.app.db)
            let volumes = try await VolumeService.volumes(onAgent: host.agentID, on: host.app.db)
            #expect(Set(limits.keys) == Set(volumes.compactMap(\.id)))
            #expect(limits.count == 2)
            let versions = try await InventoryVersions.read(onAgent: host.agentID, on: host.app.db)
            #expect(versions.ids(.volume) == Set(limits.keys))

            // Deleting a volume also covers its copies that are out of use.
            let deleted = try #require(try await Volume.find(host.guests[1].volumeID, on: host.app.db))
            deleted.setFixtureDesiredStatus(.absent)
            try await deleted.save(on: host.app.db)
            #expect(try await VolumeService.ioLimits(onAgent: host.agentID, on: host.app.db).count == 3)
            #expect(try await VolumeService.volumes(onAgent: host.agentID, on: host.app.db).count == 3)
            #expect(limits[host.guests[0].volumeID] == VolumeIOLimits(iopsTotal: 500, bpsTotal: nil))
        }
    }
}
