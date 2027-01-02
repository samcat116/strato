import AppTestSupport
import Fluent
import Foundation
import StratoShared
import Testing
import Vapor

@testable import App

/// What a replica does with reports that come in faster than it applies them.
@Suite("Waiting Report Tests", .serialized, .postgresFixture)
struct WaitingReportTests {
    private static let agentID = UUID().uuidString
    private static let vmID = UUID(), sandboxID = UUID(), volumeID = UUID(), snapshotID = UUID()
    private static let bootID = UUID()

    private static func report(
        agentID: String = agentID, freeCPU: Int = 8, _ change: (inout ObservedStateReport) -> Void = { _ in }
    ) -> ObservedStateReport {
        var report = ObservedStateReport(
            agentId: agentID, vms: [],
            resources: AgentResources(
                totalCPU: 64, availableCPU: freeCPU, totalMemory: 1 << 34, availableMemory: 1 << 33,
                totalDisk: 1 << 40, availableDisk: 1 << 39))
        change(&report)
        return report
    }

    private static func waiting(_ count: Int, bytes: Int = 1, session: UUID?) throws -> WaitingReports {
        var waiting = WaitingReports()
        for lane in 0..<count {
            waiting.append(
                .init(
                    lane: UInt64(lane + 1), envelope: try MessageEnvelope(message: report()), session: session,
                    bytes: bytes, since: .now))
        }
        return waiting
    }

    // MARK: - Where a report goes

    @Test("A newer report takes the place of the last one that waits")
    func replacesLast() throws {
        let session = UUID(), new = try MessageEnvelope(message: Self.report(freeCPU: 1))
        #expect(WaitingReports().placement(of: new, session: session, bytes: 1, tail: nil, replicaBytes: 0) == .last)
        var two = try Self.waiting(2, session: session)
        #expect(two.placement(of: new, session: session, bytes: 7, tail: 2, replicaBytes: 2) == .merged(into: 2))

        let since = two.reports.last?.since
        two.replace(at: 2, with: new, bytes: 7)
        #expect(two.reports.count == 2)
        #expect(two.bytes == 8)
        #expect(two.reports.last?.since == since)
        #expect(try two.take(2)?.envelope.decode(as: ObservedStateReport.self).resources.availableCpu == 1)
        #expect(two.take(2) == nil)
    }

    @Test("A report of another session, or one with something behind it, is never replaced")
    func keepsSessionsApart() throws {
        let session = UUID(), new = try MessageEnvelope(message: Self.report())
        let many = try Self.waiting(4, session: session)
        #expect(many.placement(of: new, session: UUID(), bytes: 1, tail: 4, replicaBytes: 4) == .last)
        #expect(many.placement(of: new, session: session, bytes: 1, tail: 5, replicaBytes: 4) == .last)
    }

    @Test("A report that can't replace another is refused when there is no room")
    func refusesWithoutRoom() throws {
        let session = UUID(), other = UUID(), new = try MessageEnvelope(message: Self.report())
        let full = try Self.waiting(WaitingReports.maximumDepth, session: session)
        #expect(full.placement(of: new, session: other, bytes: 1, tail: 16, replicaBytes: 16) == .refused)
        #expect(full.placement(of: new, session: session, bytes: 1, tail: 16, replicaBytes: 16) == .merged(into: 16))

        let one = try Self.waiting(1, session: session)
        let large = try Self.waiting(1, bytes: WaitingReports.maximumBytes, session: session)
        #expect(large.placement(of: new, session: other, bytes: 1, tail: 1, replicaBytes: 1) == .refused)
        let four = try Self.waiting(4, bytes: WaitingReports.maximumBytes / 4, session: session)
        let quarter = WaitingReports.maximumBytes / 4
        #expect(four.placement(of: new, session: session, bytes: quarter, tail: 4, replicaBytes: 4) == .merged(into: 4))
        #expect(four.placement(of: new, session: session, bytes: quarter + 1, tail: 4, replicaBytes: 4) == .refused)
        #expect(
            one.placement(
                of: new, session: session, bytes: 2, tail: 1, replicaBytes: WaitingReports.maximumReplicaBytes)
                == .refused)
        let none = WaitingReports()
        #expect(
            none.placement(
                of: new, session: session, bytes: WaitingReports.maximumBytes + 1, tail: nil, replicaBytes: 0) == .last)
        #expect(
            none.placement(
                of: new, session: session, bytes: 1, tail: nil, replicaBytes: WaitingReports.maximumReplicaBytes)
                == .refused)
    }

    // MARK: - What a newer report may hide

    enum Outcome: String, CaseIterable {
        case vmFailure, guestConfigFailure, sandboxFailure, sandboxExit, volumeFailure, snapshotFailure
        case confirmedAbsence, unrecognized, volumes, snapshots, networks, portMemberships, storageDevices
        case vm, volume, loadBalancer
        case completeInventory, acknowledgement, migrationPhase

        func add(to report: inout ObservedStateReport) {
            switch self {
            case .vmFailure:
                report.vms.values = [
                    ObservedVMState(
                        vmId: vmID, status: .shutdown, observedGeneration: 1, lastError: "no disk", failedGeneration: 2)
                ]
            case .guestConfigFailure:
                var vm = ObservedVMState(vmId: vmID, status: .running, observedGeneration: 1)
                vm.guestConfigFailedGeneration = 3
                report.vms.values = [vm]
            case .sandboxFailure:
                report.sandboxes.values = [
                    ObservedSandboxState(
                        sandboxId: sandboxID, status: .stopped, observedGeneration: 1, lastError: "no image",
                        failedGeneration: 2)
                ]
            case .sandboxExit:
                report.sandboxes.values = [
                    ObservedSandboxState(sandboxId: sandboxID, status: .exited, observedGeneration: 1, exitCode: 3)
                ]
            case .volumeFailure:
                report.volumes = .with {
                    $0.values = [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true, observedGeneration: 1, lastError: "disk full",
                            failedGeneration: 2)
                    ]
                }
            case .snapshotFailure:
                report.snapshots = .with {
                    $0.values = [
                        ObservedSnapshotState(
                            snapshotId: snapshotID, kind: .volumeSnapshot, parentId: volumeID, present: false,
                            observedGeneration: 1, lastError: "disk full", failedGeneration: 2)
                    ]
                }
            case .confirmedAbsence:
                report.confirmedAbsences = .with {
                    $0.values = [ConfirmedWorkloadAbsence(kind: .vm, workloadId: vmID, generation: 4)]
                }
            case .unrecognized:
                report.unrecognized.values = [UnrecognizedWorkload(kind: .vm, workloadId: vmID, observedGeneration: 1)]
            case .vm: report.vms.values = [ObservedVMState(vmId: vmID, status: .running, observedGeneration: 1)]
            case .volume:
                report.volumes.values = [
                    ObservedVolumeState(volumeId: volumeID, present: true, observedGeneration: 1)
                ]
            case .loadBalancer: report.loadBalancers.values = [.with { $0.id = volumeID.uuidString }]
            case .volumes: report.volumes = .init()
            case .snapshots: report.snapshots = .init()
            case .networks: report.networks = .init()
            case .portMemberships: report.portMemberships = .init()
            case .storageDevices: report.storageDevices = .init()
            case .completeInventory: report.clearManifestStatus()
            case .acknowledgement:
                report.resourceEnforcement.acknowledgements.values = [
                    .with {
                        $0.kind = .vm
                        $0.workloadID = vmID.uuidString
                        $0.appliedGeneration = 2
                    }
                ]
            case .migrationPhase:
                report.migrations = .with {
                    $0.values = [
                        .with {
                            $0.migrationID = vmID.uuidString
                            $0.vmID = vmID.uuidString
                            $0.role = .source
                            $0.phase = .released
                        }
                    ]
                }
            }
        }
    }

    /// Two reports one after the other that only differ in what `outcome` adds.
    private static func reports(with outcome: Outcome) -> (old: ObservedStateReport, plain: ObservedStateReport) {
        func base(_ sequence: Int64) -> ObservedStateReport {
            report {
                $0.resourceEnforcement = .with {
                    $0.agentBootID = bootID.uuidString
                    $0.sequence = sequence
                    $0.inventoryComplete = true
                }
                if outcome == .completeInventory {
                    $0.manifestStatus = .with { $0.inventoryComplete = false }
                }
            }
        }
        var old = base(1)
        outcome.add(to: &old)
        return (old, base(2))
    }

    @Test("An outcome that the newer report doesn't have keeps the older one waiting", arguments: Outcome.allCases)
    func keepsOutcomes(_ outcome: Outcome) {
        let (old, plain) = Self.reports(with: outcome)
        #expect(!plain.saysEverything(in: old))
        var repeated = plain
        outcome.add(to: &repeated)
        #expect(repeated.saysEverything(in: old))
        #expect(repeated.saysEverything(in: plain.settingSequence(1)))
    }

    @Test("A retry of something that failed doesn't hide the failure")
    func keepsFailureBeforeRetry() throws {
        for outcome in [Outcome.vmFailure, .sandboxFailure, .volumeFailure, .snapshotFailure] {
            var (old, retry) = Self.reports(with: outcome)
            outcome.add(to: &retry)
            for index in retry.vms.values.indices { retry.vms.values[index].convergencePhase = "booting" }
            for index in retry.sandboxes.values.indices { retry.sandboxes.values[index].convergencePhase = "booting" }
            if retry.hasVolumes { retry.volumes.values[0].convergencePhase = "creating" }
            if retry.hasSnapshots { retry.snapshots.values[0].convergencePhase = "creating" }
            #expect(!retry.saysEverything(in: old), "\(outcome)")
            // Nothing settles from a report with a phase, so a later one may replace it.
            old = retry.settingSequence(1)
            #expect(retry.saysEverything(in: old), "\(outcome)")
        }
    }

    @Test("A failed probe doesn't hide the last known status or facts")
    func keepsKnownFacts() {
        for outcome in [Outcome.vm, .sandboxExit] {
            var (old, new) = Self.reports(with: outcome)
            outcome.add(to: &new)
            for index in new.vms.values.indices { new.vms.values[index].status = .unknown }
            for index in new.sandboxes.values.indices { new.sandboxes.values[index].status = .unknown }
            #expect(!new.saysEverything(in: old), "\(outcome)")
            old = new.settingSequence(1)
            #expect(new.saysEverything(in: old), "\(outcome)")
        }
        for outcome in [Outcome.vm, .volume, .snapshotFailure, .sandboxExit, .loadBalancer] {
            var (old, new) = Self.reports(with: outcome)
            outcome.add(to: &new)
            #expect(new.saysEverything(in: old), "\(outcome)")
            for index in old.vms.values.indices { old.vms.values[index].guestInfo = .init() }
            for index in old.volumes.values.indices { old.volumes.values[index].sizeBytes = 1 }
            for index in old.sandboxes.values.indices {
                old.sandboxes.values[index].suspensionStorageEstimateBytes = 1
            }
            for index in old.loadBalancers.values.indices {
                old.loadBalancers.values[index].backends.values = [.with { $0.id = Self.vmID.uuidString }]
            }
            for index in old.snapshots.values.indices {
                old.snapshots.values[index].facts = .with { $0.currentSizeBytes = 1 }
                new.snapshots.values[index].facts = .with { $0.sizeBytes = 1 }
            }
            #expect(!new.saysEverything(in: old), "\(outcome)")
            for index in new.vms.values.indices { new.vms.values[index].guestInfo = .init() }
            for index in new.volumes.values.indices { new.volumes.values[index].sizeBytes = 2 }
            for index in new.sandboxes.values.indices {
                new.sandboxes.values[index].suspensionStorageEstimateBytes = 2
            }
            for index in new.loadBalancers.values.indices {
                new.loadBalancers.values[index].backends = old.loadBalancers.values[index].backends
            }
            for index in new.snapshots.values.indices { new.snapshots.values[index].facts.currentSizeBytes = 2 }
            #expect(new.saysEverything(in: old), "\(outcome)")
        }
    }

    @Test("A failed look at object storage doesn't hide what the last one saw")
    func keepsObjectStorageFacts() {
        var (old, new) = Self.reports(with: .volumes)
        old.volumes = .init()
        new.volumes = .init()
        let account = UUID().uuidString
        func storage(_ release: String, accounts: [String]) -> ObservedObjectStorage {
            .with {
                $0.gatewayID = Self.vmID.uuidString
                $0.release = release
                $0.accounts.values = accounts.map { id in .with { $0.accountID = id } }
            }
        }
        old.objectStorage = storage("20.2.0", accounts: [account])
        #expect(!new.saysEverything(in: old))
        new.objectStorage = .with {
            $0.gatewayID = Self.vmID.uuidString
            $0.lastError = "timed out"
        }
        #expect(!new.saysEverything(in: old))
        new.objectStorage = storage("20.2.1", accounts: [UUID().uuidString])
        #expect(!new.saysEverything(in: old))
        new.objectStorage = storage("20.2.1", accounts: [UUID().uuidString, account])
        #expect(new.saysEverything(in: old))
    }

    @Test("Partial sections and lost entries keep the older report waiting")
    func keepsListedEntries() {
        for outcome in [Outcome.vm, .volume, .loadBalancer] {
            var (old, emptied) = Self.reports(with: outcome)
            if old.hasVolumes { emptied.volumes = .init() }
            if old.hasLoadBalancers {
                emptied.loadBalancers.values = [.with { $0.id = Self.snapshotID.uuidString }]
            }
            #expect(!emptied.saysEverything(in: old), "\(outcome)")
            old.vms = .init()
            old.volumes = .init()
            old.loadBalancers = .init()
            emptied.volumes = .init()
            emptied.loadBalancers = emptied.hasLoadBalancers ? emptied.loadBalancers : .init()
            #expect(emptied.saysEverything(in: old), "\(outcome)")
        }
    }

    @Test("Another agent process or an older sequence number never replaces a report")
    func keepsEnforcementOrder() {
        let (old, new) = Self.reports(with: .volumes)
        #expect(!old.settingSequence(1).saysEverything(in: old.settingSequence(1)))
        var restarted = new
        restarted.volumes = .init()
        #expect(restarted.saysEverything(in: old))
        restarted.resourceEnforcement.agentBootID = UUID().uuidString
        #expect(!restarted.saysEverything(in: old))
    }

    // MARK: - With a database that doesn't answer

    @Test("Reports of a blocked host stay few, others go on, and the last state wins after a reconnect")
    func boundsBacklog() async throws {
        try await withTestApp(maxConnectionsPerEventLoop: 6) { app in
            let builder = TestDataBuilder(db: app.db)
            _ = try await builder.createOrganization(name: "Waiting Org")
            let service = app.agentService
            let blocked = try await builder.registerAgent(on: app, named: "blocked")
            let other = try await builder.registerAgent(on: app, named: "other")
            let blockedID = try #require(UUID(uuidString: blocked)), otherID = try #require(UUID(uuidString: other))
            let blockedKey = AgentIdentity(trustDomain: "strato.local", name: "blocked").key
            let otherKey = AgentIdentity(trustDomain: "strato.local", name: "other").key
            let first = UUID(), second = UUID(), otherSession = UUID()
            try await service.beginObservedInventorySession(for: blockedKey, sessionID: first)
            try await service.beginObservedInventorySession(for: otherKey, sessionID: otherSession)

            @Sendable func send(_ agentID: String, _ key: String, _ session: UUID, freeCPU: Int) async throws -> Task<
                Void, Never
            > {
                let envelope = try MessageEnvelope(message: Self.report(agentID: agentID, freeCPU: freeCPU))
                return try #require(
                    await service.acceptObservedStateReport(
                        envelope, bytes: 1000, fromAgentKey: key, inventorySession: session))
            }

            let (reconnect, last) = try await InventorySessionFence.withLock(
                agentID: blockedID, on: app.db, logger: app.logger
            ) { _ in
                // One report is being applied, and stuck, before the others come in.
                _ = try await send(blocked, blockedKey, first, freeCPU: 1)
                while await service.waitingReports[blockedKey] != nil { await Task.yield() }
                for index in 0..<40 { _ = try await send(blocked, blockedKey, first, freeCPU: 1 + index % 10) }
                let waiting = try #require(await service.waitingReports[blockedKey])
                #expect(waiting.reports.count == 1)

                try await send(other, otherKey, otherSession, freeCPU: 33).value
                #expect(try await Agent.find(otherID, on: app.db)?.resources.availableCpu == 33)

                // The agent reconnects while its old reports still wait.
                let tail = await service.lastPlace(ofLane: blockedKey)
                let reconnect = Task {
                    try await service.beginObservedInventorySession(for: blockedKey, sessionID: second)
                }
                while await service.lastPlace(ofLane: blockedKey) == tail { await Task.yield() }
                var last = try await send(blocked, blockedKey, second, freeCPU: 20)
                for index in 0..<20 { last = try await send(blocked, blockedKey, second, freeCPU: 21 + index) }
                let sessions = try #require(await service.waitingReports[blockedKey]).reports.map(\.session)
                #expect(sessions == [first, second])
                return (reconnect, last)
            }
            try await reconnect.value
            await last.value
            #expect(try await Agent.find(blockedID, on: app.db)?.resources.availableCpu == 40)
            #expect(await service.waitingReports.isEmpty)
        }
    }

    @Test("A replica that stops lets go of the reports that still wait")
    func stopsWithBacklog() async throws {
        try await withTestApp(maxConnectionsPerEventLoop: 6) { app in
            let service = app.agentService
            let builder = TestDataBuilder(db: app.db)
            _ = try await builder.createOrganization(name: "Waiting Org")
            let id = try await builder.registerAgent(on: app, named: "blocked")
            let agentID = try #require(UUID(uuidString: id))
            let key = AgentIdentity(trustDomain: "strato.local", name: "blocked").key
            let session = UUID()
            try await service.beginObservedInventorySession(for: key, sessionID: session)
            try await InventorySessionFence.withLock(agentID: agentID, on: app.db, logger: app.logger) { _ in
                for index in 0..<10 {
                    _ = await service.acceptObservedStateReport(
                        try MessageEnvelope(message: Self.report(agentID: id, freeCPU: 1 + index)), bytes: 1000,
                        fromAgentKey: key, inventorySession: session)
                }
                await app.backgroundTasks.drain(timeout: .seconds(5))
                #expect(await service.waitingReports.isEmpty)
            }
            #expect(try await Agent.find(agentID, on: app.db)?.resources.availableCpu != 10)
        }
    }
}

extension ObservedStateReport {
    fileprivate func settingSequence(_ sequence: Int64) -> ObservedStateReport {
        var copy = self
        copy.resourceEnforcement.sequence = sequence
        return copy
    }
}

extension AgentService {
    fileprivate func lastPlace(ofLane agentKey: String) -> UInt64? { reportTails[agentKey]?.id }
}
