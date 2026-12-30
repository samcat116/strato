import Crypto
import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// The control plane's half of a live migration (STR-13, ADR 0015): who may
/// move, what each agent is told, and when the VM changes hands.
@Suite("VM live migration", .serialized, .postgresFixture)
final class VMLiveMigrationTests {
    private struct Lab {
        let app: Application
        let builder: TestDataBuilder
        let fixture: ProjectFixture
        let user: User
        let site: Site
        let source: String
        let target: String
        let vm: VM
        let volume: Volume
        let reservations: InMemoryCoordinationStore

        var vmID: UUID { get throws { try vm.requireID() } }
        var service: VMMigrationService { VMMigrationService(app: app) }
        func currentVM() async throws -> VM { try #require(await VM.find(vm.id, on: app.db)) }
        func currentVolume() async throws -> Volume { try #require(await Volume.find(volume.id, on: app.db)) }
        /// What the VM holds on the target while it is on its way.
        func reservedOnTarget() async -> Int {
            await reservations.reservedTotal(agentKey: CoordinationService.reservationKey(agentId: target)).cpu
        }
        func current(_ migration: VMMigration) async throws -> VMMigration {
            try #require(await VMMigration.find(migration.id, on: app.db))
        }
        func start(to target: String? = nil) async throws -> VMMigration {
            try await service.start(
                vmID: vmID, targetAgentID: target.flatMap(UUID.init(uuidString:)), requestedByID: user.requireID(),
                on: app.db)
        }
        func desired(_ agent: String) async throws -> DesiredStateMessage {
            try await app.desiredStateAssembler.assemble(agentId: agent)
        }
        func directive(_ agent: String) async throws -> VMMigrationDirective? {
            try await desired(agent).migrations.values.first?.directive
        }

        @discardableResult
        func report(
            _ agent: String, _ migration: VMMigration? = nil, _ phase: VMMigrationPhase = .preparing,
            error: String? = nil, vmStatus: VMStatus? = nil, unrecognized: [UnrecognizedWorkload] = [],
            holdsVolume: Bool = false
        ) async throws -> ObservedStateApplier.UnrecognizedOutcome {
            var message = ObservedStateReport(
                agentId: agent,
                vms: try vmStatus.map {
                    [ObservedVMState(vmId: try vmID, status: $0, observedGeneration: 1)]
                } ?? [],
                resources: VMLiveMigrationTests.resources,
                unrecognized: unrecognized,
                volumes: holdsVolume
                    ? [ObservedVolumeState(volumeId: try volume.requireID(), present: true, observedGeneration: 0)]
                    : [])
            if let migration {
                var side = ObservedVMMigration()
                side.migrationID = try migration.requireID().uuidString
                side.vmID = try vmID.uuidString
                side.role = migration.sourceAgentID.uuidString == agent ? .source : .target
                side.phase = phase
                if let error { side.lastError = error }
                message.migrations.values = [side]
            }
            return try await app.observedStateApplier.apply(message, at: .testing(Date()))
        }
    }

    static let resources = AgentResources(
        totalCPU: 16, availableCPU: 16, totalMemory: 1 << 34, availableMemory: 1 << 34,
        totalDisk: 1 << 40, availableDisk: 1 << 40)

    private static func registerHost(
        _ name: String, on app: Application, builder: TestDataBuilder, siteID: UUID,
        cpuModel: String = "EPYC 9354", cpuVendor: String = "AuthenticAMD", cpuTypes: [String]? = nil,
        accelerated: Bool = true, endpoint: String? = "host:16510", ceph: Bool = true
    ) async throws -> String {
        let checkedAt = Date()
        func healthy(
            _ id: NodeDependencyID, _ role: NodeDependencyRole, _ capabilities: [NodeCapability]
        ) -> NodeDependencyObservation {
            NodeDependencyObservation(
                id: id, role: role, desiredState: .required, ownership: .observeOnly,
                supervisorState: .active, compatibility: .compatible, functionalState: .healthy,
                checkedAt: checkedAt, lastHealthyAt: checkedAt, affectedCapabilities: capabilities)
        }
        return try await builder.registerAgent(
            on: app, named: name,
            hypervisors: [
                HypervisorSupport(
                    type: .qemu, available: true, accelerated: accelerated, supportsVolumeIOLimits: true,
                    supportsLiveMigration: endpoint != nil, liveMigrationEndpoint: endpoint,
                    cpuTypes: cpuTypes)
            ],
            hostInfo: HostInfo(cpuModel: cpuModel, cpuVendor: cpuVendor),
            dependencyObservations: [
                healthy(.libvirt, .compute, [.qemuPlacement]),
                healthy(.ovnOvs, .networking, [.overlayNetworking, .networkResolver]),
            ] + (ceph ? [healthy(.cephClient, .storage, [.cephVolumes])] : []),
            siteID: siteID)
    }

    /// Two alike hosts in one site, and a running VM on Ceph on the first.
    private func withLab(_ test: (Lab) async throws -> Void) async throws {
        try await withProjectApp(prefix: "move") { app, builder, fixture in
            let reservations = InMemoryCoordinationStore()
            app.coordination = CoordinationService(store: reservations, logger: app.logger)
            app.secretsEncryption = SecretsEncryptionService(key: SymmetricKey(size: .bits256))
            let site = try await builder.placementSite(for: fixture.project)
            let siteID = try site.requireID()
            let source = try await Self.registerHost("source", on: app, builder: builder, siteID: siteID)
            let target = try await Self.registerHost("target", on: app, builder: builder, siteID: siteID)

            func secret(_ purpose: StoredSecretPurpose) async throws -> UUID {
                let secret = StoredSecret(
                    purpose: purpose, encryptedValue: try app.secretsEncryption.encrypt("[client.x]\nkey = k\n"))
                try await secret.create(on: app.db)
                return try secret.requireID()
            }
            let cluster = CephCluster(
                siteID: siteID, fsid: UUID().uuidString.lowercased(), monEndpoints: ["v2:mon:3300"],
                clientName: "client.observer", keyringSecretRef: try await secret(.cephClusterObserverKeyring))
            try await cluster.create(on: app.db)
            let access = CephProjectAccess(
                clusterID: try cluster.requireID(), projectID: try fixture.project.requireID(),
                clientName: "client.x", keyringSecretRef: try await secret(.cephProjectKeyring))
            try await access.create(on: app.db)
            let pool = StoragePool(
                name: "shared", mode: .ceph, backing: .filesystem, siteID: siteID,
                cephClusterID: try cluster.requireID(),
                cephProjectAccessID: try access.requireID(), cephPoolName: "rbd", cephNamespace: "x")
            try await pool.create(on: app.db)

            let vm = try await builder.createVM(name: "traveller", project: fixture.project)
            vm.hypervisorId = source
            vm.setStatus(.running)
            vm.desiredStatus = .running
            vm.generation = 1
            vm.observedGeneration = 1
            try await vm.save(on: app.db)
            let volume = try await builder.createVolume(
                name: "root", project: fixture.project, format: .raw, volumeType: .boot, status: .attached,
                generation: 1, observedGeneration: 1, poolID: try pool.requireID(), vmID: try vm.requireID(),
                deviceName: "disk0", bootOrder: 0, attachedAgentID: source, createdBy: fixture.user)
            volume.reconcilerAgentId = source
            let clusterID = try cluster.requireID()
            let credentialID = access.$keyringSecret.id
            volume.diskAttachment = .rbd(
                pool: "rbd", image: CephVolumeStorage.imageName(volumeId: try volume.requireID()), namespace: "x",
                user: "x", monEndpoints: ["v2:mon:3300"], clusterId: clusterID, credentialId: credentialID,
                configPath: CephVolumeStorage.configPath(clusterId: clusterID, credentialId: credentialID))
            try await volume.save(on: app.db)

            try await test(
                Lab(
                    app: app, builder: builder, fixture: fixture, user: fixture.user, site: site, source: source,
                    target: target, vm: vm, volume: volume, reservations: reservations))
        }
    }

    private func expectConflict(
        _ fragment: String, sourceLocation: SourceLocation = #_sourceLocation,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            Issue.record("Expected a conflict naming '\(fragment)'", sourceLocation: sourceLocation)
        } catch let abort as Abort {
            #expect(abort.status == .conflict, sourceLocation: sourceLocation)
            #expect(abort.reason.contains(fragment), "\(abort.reason)", sourceLocation: sourceLocation)
        } catch {
            Issue.record("Unexpected error: \(error)", sourceLocation: sourceLocation)
        }
    }

    /// Lets a host prove that it can run burstable VMs, as its heartbeats would.
    private func reportBurstableSupport(_ agentID: String, on app: Application) async throws {
        let calm = PressureStallTelemetry.available(
            some: .init(average10: 0, average60: 0, average300: 0, totalMicroseconds: 0), full: nil)
        let agent = try #require(try await Agent.find(UUID(uuidString: agentID), on: app.db))
        let now = try await ClusterClock.read(on: app.db).date
        agent.resourceClassEnforcement = [
            .init(
                backend: .qemuVM, controllersDelegated: true, stableOwnership: true,
                preExecutionEnforcement: true, effectiveReadback: true)
        ]
        agent.resourceTelemetry = HostResourceTelemetry(
            sampledAt: now, health: .healthy, cpuPressure: calm, memoryPressure: calm,
            ioPressure: .unavailable, swapTotalBytes: .unavailable, swapUsedBytes: .unavailable,
            zswapStoredBytes: .unavailable, zswapPoolBytes: .unavailable, zramUsedBytes: .unavailable,
            majorFaultsTotal: .unavailable, reclaimScannedPagesTotal: .unavailable,
            reclaimReclaimedPagesTotal: .unavailable, oomKillsTotal: .unavailable, mglruEnabled: .unavailable)
        agent.resourceTelemetryReceivedAt = now
        try await agent.save(on: app.db)
    }

    // MARK: - The whole way

    @Test("A VM moves to the other host and is only then its own")
    func successfulMove() async throws {
        try await withLab { lab in
            let migration = try await lab.start()
            #expect(migration.targetAgentID.uuidString == lab.target)
            #expect(await lab.reservedOnTarget() == 2)

            // Both sides learn who the other one is. The VM is still the source's.
            let toSource = try await lab.desired(lab.source)
            let sourceSide = try #require(toSource.migrations.values.first)
            #expect(sourceSide.role == .source)
            #expect(sourceSide.directive == .run)
            #expect(sourceSide.peerSpiffeID == agentKey("target"))
            #expect(sourceSide.peerEndpoint == "host:16510")
            #expect(toSource.vms.values.map(\.vmID) == [try lab.vmID.uuidString])

            let toTarget = try await lab.desired(lab.target)
            let targetSide = try #require(toTarget.migrations.values.first)
            #expect(targetSide.role == .target)
            #expect(targetSide.peerSpiffeID == agentKey("source"))
            #expect(targetSide.vm.vmID == (try lab.vmID.uuidString))
            #expect(targetSide.vm.spec.volumes.values.count == 1)
            let volume = try #require(targetSide.volumes.values.first)
            #expect(volume.attachment.vmID == (try lab.vmID.uuidString))
            guard case .ceph = volume.storage.value else {
                Issue.record("The target needs its own way to the volume")
                return
            }
            #expect(toTarget.vms.values.isEmpty)
            #expect(toTarget.volumes.values.isEmpty)

            // The source has handed over and reports a paused VM. Nobody knows
            // yet where it runs, so nothing about it changes.
            try await lab.report(lab.source, migration, .handedOver, vmStatus: .paused)
            #expect(try await lab.currentVM().status == .running)
            #expect(try await lab.currentVM().hypervisorId == lab.source)

            let arrival = try await lab.report(lab.target, migration, .arrived, vmStatus: .running)
            #expect(arrival.desiredStateChanged)
            #expect(arrival.peersToSync == [lab.source])
            #expect(try await lab.currentVM().hypervisorId == lab.target)
            #expect(try await lab.currentVM().generation == 1)
            #expect(try await lab.currentVolume().attachedAgentId == lab.target)
            #expect(try await lab.currentVolume().reconcilerAgentId == lab.target)
            #expect(try await lab.directive(lab.source) == .releaseSource)
            #expect(try await lab.desired(lab.source).vms.values.isEmpty)
            #expect(try await lab.desired(lab.target).vms.values.count == 1)
            #expect(try await lab.desired(lab.target).volumes.values.count == 1)
            #expect(await lab.reservedOnTarget() == 0)

            // What the source still holds is expected, not a stray.
            try await lab.report(
                lab.source, migration, .handedOver,
                unrecognized: [
                    UnrecognizedWorkload(
                        kind: .vm, workloadId: try lab.vmID, observedGeneration: 1, status: "Paused")
                ])
            #expect(try await AgentWorkloadClaim.query(on: lab.app.db).count() == 0)

            try await lab.report(lab.source, migration, .released)
            #expect(try await lab.current(migration).status == .completing)
            try await lab.report(lab.target, migration, .arrived, vmStatus: .running, holdsVolume: true)
            let done = try await lab.current(migration)
            #expect(done.status == .succeeded)
            #expect(done.error == nil)
            #expect(done.finishedAt != nil)
            #expect(try await lab.directive(lab.source) == nil)
            #expect(try await lab.directive(lab.target) == nil)
            #expect(try await lab.currentVM().status == .running)

            // And back again.
            let back = try await lab.start()
            #expect(back.targetAgentID.uuidString == lab.source)
        }
    }

    @Test("A VM on a network without IPv4 doesn't move to a host with an older agent")
    func outdatedTargetForIPv6OnlyNetwork() async throws {
        try await withLab { lab in
            let network = LogicalNetwork(
                name: "six", subnet: nil, gateway: nil, subnet6: "fd00:66::/64", gateway6: "fd00:66::1",
                projectID: try lab.fixture.project.requireID(), siteID: try lab.site.requireID())
            try await network.save(on: lab.app.db)
            try await VMNetworkInterface(
                vmID: lab.vmID, logicalNetworkID: network.requireID(), macAddress: "52:54:00:00:00:01"
            ).save(on: lab.app.db)
            // The network controller is the first host, so only the target is outdated.
            try await lab.app.db.requireSQL().raw(
                """
                UPDATE agents SET protocol_capabilities =
                    protocol_capabilities::jsonb || to_jsonb(\(bind: AgentProtocolCompatibility.ipv6OnlyNetworks)::text)
                WHERE id = \(bind: #require(UUID(uuidString: lab.source)))
                """
            ).run()
            await expectConflict("too old for the VM's network") { _ = try await lab.start(to: lab.target) }
        }
    }

    @Test("A burstable VM reserves on the other host what it was admitted with")
    func burstableMoveKeepsItsAdmission() async throws {
        try await withLab { lab in
            try await reportBurstableSupport(lab.target, on: lab.app)
            let vm = try await lab.currentVM()
            let memory = WorkloadMemoryReservation(guestBytes: vm.memory, backendOverheadBytes: 128 << 20)
            let early = try WorkloadResourceClassPolicy(
                kind: .burstable, cpuAllocationRatio: 2, memoryAllocationRatio: 1, memoryHighPercent: 99)
            // One CPU at 2:1 and one more at 4:1. Today's class alone says half a CPU.
            let admitted = WorkloadAdmittedReservation(cpus: 1, memory: memory, policy: early)
                .growing(cpus: 2, memory: memory, policy: .burstable)
            vm.cpu = 2
            vm.resourceClass = try WorkloadResourceClassSnapshot(
                classID: WorkloadResourceClassSnapshot.burstableID, siteID: try lab.site.requireID(), revision: 4,
                policy: .burstable)
            vm.admittedReservation = admitted
            try await vm.save(on: lab.app.db)

            _ = try await lab.start()
            let reserved = await lab.reservations.reservedTotal(
                agentKey: CoordinationService.reservationKey(agentId: lab.target))
            #expect(reserved.cpuMicroUnits == 750_000)
            #expect(reserved.memory == admitted.effectiveMemoryBytes)
        }
    }

    @Test("A move ends the old host's right to the VM's certificates, and says so once")
    func moveInvalidatesIdentity() async throws {
        try await withLab { lab in
            let registration = try await GuestIdentity.register(
                vmID: lab.vmID, organizationID: nil, createdBy: nil, on: lab.app.db)
            try await registration.setCertificateIssuance(inTrustDomain: "org-1.strato.local", on: lab.app.db)
            let placement = try #require(try await lab.currentVM().placementGeneration)

            let migration = try await lab.start()
            for _ in 0..<2 { try await lab.report(lab.target, migration, .arrived, vmStatus: .running) }

            let events = try await AuditEvent.query(on: lab.app.db)
                .filter(\.$eventType == AuditEventType.guestIdentityInvalidated.rawValue).all()
            #expect(events.count == 1)
            let metadata = try #require(events.first?.metadata)
            #expect(metadata["reason"] == "placement_changed")
            #expect(metadata["agentId"] == lab.source)
            #expect(metadata["newAgentId"] == lab.target)
            #expect(metadata["placementGeneration"] == String(placement))
        }
    }

    @Test("A source that has let go early does not leave the VM without an owner")
    func releaseBeforeArrivalIsReported() async throws {
        try await withLab { lab in
            let migration = try await lab.start()
            // The target told it directly, before telling the control plane.
            try await lab.report(lab.source, migration, .released)
            #expect(try await lab.currentVM().hypervisorId == lab.source)
            #expect(try await lab.currentVM().status == .running)
            #expect(try await lab.currentVolume().status == .attached)
            try await lab.report(lab.target, migration, .arrived, vmStatus: .running, holdsVolume: true)
            #expect(try await lab.currentVM().hypervisorId == lab.target)
            #expect(try await lab.current(migration).status == .completing)
            try await lab.report(lab.target, migration, .arrived, vmStatus: .running, holdsVolume: true)
            #expect(try await lab.current(migration).status == .succeeded)
        }
    }

    // MARK: - Failure

    @Test("A failed move leaves the VM where it was, with the reason")
    func failedMove() async throws {
        try await withLab { lab in
            let migration = try await lab.start()
            try await lab.report(lab.source, migration, .retained, error: "the link broke", vmStatus: .running)
            let failed = try await lab.current(migration)
            #expect(failed.status == .failed)
            #expect(failed.error == "the link broke")
            #expect(try await lab.currentVM().hypervisorId == lab.source)
            #expect(try await lab.directive(lab.source) == nil)
            #expect(try await lab.directive(lab.target) == nil)
            #expect(await lab.reservedOnTarget() == 0)
        }
    }

    @Test("A source that handed over is told to resume only on the target's word")
    func resumeNeedsTheTargetsAnswer() async throws {
        try await withLab { lab in
            let migration = try await lab.start()
            try await lab.report(lab.source, migration, .handedOver, vmStatus: .paused)
            _ = try await lab.service.cancel(try migration.requireID(), on: lab.app.db)
            #expect(try await lab.directive(lab.source) == .cancel)
            await lab.service.sweep(at: .testing(Date().addingTimeInterval(86_400)))
            #expect(try await lab.directive(lab.source) == .cancel)

            try await lab.report(lab.target, migration, .absent)
            #expect(try await lab.directive(lab.source) == .keepSource)
            #expect(try await lab.currentVM().hypervisorId == lab.source)
            try await lab.report(lab.source, migration, .retained, vmStatus: .running)
            let ended = try await lab.current(migration)
            #expect(ended.status == .cancelled)
            #expect(ended.error == nil)
        }
    }

    @Test("A guest that arrives after a cancel stays where it arrived")
    func arrivalBeatsCancel() async throws {
        try await withLab { lab in
            let migration = try await lab.start()
            _ = try await lab.service.cancel(try migration.requireID(), on: lab.app.db)
            try await lab.report(lab.target, migration, .arrived, vmStatus: .running)
            #expect(try await lab.currentVM().hypervisorId == lab.target)
            #expect(try await lab.directive(lab.source) == .releaseSource)
            await expectConflict("already moved") {
                _ = try await lab.service.cancel(try migration.requireID(), on: lab.app.db)
            }
        }
    }

    @Test("Deadlines cancel a move, and free the VM of an agent that never answers a verdict")
    func deadlines() async throws {
        try await withLab { lab in
            let migration = try await lab.start()
            await lab.service.sweep(at: .testing(Date()))
            #expect(try await lab.current(migration).status == .running)
            await lab.service.sweep(at: .testing(Date().addingTimeInterval(3_600)))
            #expect(try await lab.current(migration).status == .cancelling)
            #expect(try await lab.directive(lab.target) == .cancel)

            // It arrived after all, and then the source goes silent.
            try await lab.report(lab.target, migration, .arrived, vmStatus: .running, holdsVolume: true)
            await expectConflict("being moved") {
                try await VMMigrationFreeze.requireSettled(vmID: lab.vmID, on: lab.app.db)
            }
            await lab.service.sweep(at: .testing(Date().addingTimeInterval(3_600)))
            #expect(try await lab.current(migration).status == .succeeded)
            try await VMMigrationFreeze.requireSettled(vmID: lab.vmID, on: lab.app.db)

            // The source still hears what to do when it comes back, and cannot
            // take the VM again before it has.
            #expect(try await lab.directive(lab.source) == .releaseSource)
            #expect(try await lab.directive(lab.target) == nil)
            await expectConflict("cleaning up") { _ = try await lab.start(to: lab.source) }
            try await lab.report(lab.source, migration, .released)
            #expect(try await lab.directive(lab.source) == nil)
        }
    }

    @Test("Only an offline target can be declared gone, and then the source resumes")
    func targetDeclaredGone() async throws {
        try await withLab { lab in
            let migration = try await lab.start()
            let id = try migration.requireID()
            try await lab.report(lab.source, migration, .handedOver, vmStatus: .paused)
            await expectConflict("is online") {
                _ = try await lab.service.cancel(id, targetIsGone: true, on: lab.app.db)
            }
            let target = try #require(await Agent.find(UUID(uuidString: lab.target), on: lab.app.db))
            target.lastHeartbeat = Date().addingTimeInterval(-3_600)
            try await target.save(on: lab.app.db)
            _ = try await lab.service.cancel(id, targetIsGone: true, on: lab.app.db)
            #expect(try await lab.directive(lab.source) == .keepSource)
        }
    }

    @Test("An agent cannot speak for the other side")
    func rolesAreChecked() async throws {
        try await withLab { lab in
            let migration = try await lab.start()
            let outsider = try await Self.registerHost(
                "outsider", on: lab.app, builder: lab.builder, siteID: lab.site.requireID())
            try await lab.report(outsider, migration, .arrived)
            #expect(try await lab.currentVM().hypervisorId == lab.source)

            // The source claiming to be the target.
            let impostor = VMMigration(
                vmID: try lab.vmID, sourceAgentID: migration.targetAgentID, targetAgentID: migration.sourceAgentID,
                requestedByID: nil, deadline: Date())
            impostor.id = migration.id
            try await lab.report(lab.source, impostor, .arrived)
            #expect(try await lab.currentVM().hypervisorId == lab.source)
            #expect(try await lab.current(migration).targetPhase == nil)
        }
    }

    // MARK: - While it moves

    @Test("A VM on its way is not read as lost, and a mass loss is not suspected")
    func absenceWhileMoving() async throws {
        try await withLab { lab in
            _ = try await lab.start()
            let report = ObservedStateReport(agentId: lab.source, vms: [], resources: Self.resources, volumes: [])
            let counts = try await ObservedInventoryGuard.counts(for: report, on: lab.app.db)
            #expect(counts.values.allSatisfy { $0.placed == 0 && $0.destructiveAbsences == 0 })
            try await lab.app.observedStateApplier.apply(report, at: .testing(Date()))
            #expect(try await lab.currentVM().status == .running)
            #expect(try await lab.currentVolume().status == .attached)
        }
    }

    @Test("Other changes to a moving VM are refused through the API")
    func mutationsAreRefused() async throws {
        try await withLab { lab in
            let migration = try await lab.start()
            let vmPath = "/api/vms/\(try lab.vmID)"
            let requests: [(HTTPMethod, String)] = [
                (.POST, "\(vmPath)/stop"), (.POST, "\(vmPath)/pause"), (.POST, "\(vmPath)/restart"),
                (.DELETE, vmPath), (.POST, "\(vmPath)/migrate"), (.PATCH, vmPath),
            ]
            for (method, path) in requests {
                try await lab.app.test(method, path) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: lab.fixture.token)
                    if method == .PATCH { try req.content.encode(["tags": ["tier": "gold"]]) }
                } afterResponse: { response async throws in
                    #expect(response.status == .conflict, "\(method) \(path): \(response.body.string)")
                    #expect(response.body.string.contains("being moved"), "\(method) \(path)")
                }
            }
            let agent = try #require(await Agent.find(UUID(uuidString: lab.target), on: lab.app.db))
            await expectConflict("Wait for the moves") {
                try await VMMigration.requireNoneActive(on: agent, before: "deregistering it", db: lab.app.db)
            }
            #expect(try await lab.current(migration).status == .running)
            await expectConflict("being moved") {
                _ = try await VMGuestConfigMutation(dispatch: FakeAgentDispatch(), logger: lab.app.logger).replace(
                    nil, on: lab.vm, actor: .user(lab.user.requireID()), context: nil, db: lab.app.db, app: lab.app)
            }
        }
    }

    @Test("A change to a volume that commits first is seen by the move that waited for it")
    func volumeChangeBeforeStart() async throws {
        try await withLab { lab in
            let (locked, ready) = AsyncStream.makeStream(of: Void.self)
            let volume = try await lab.currentVolume()
            async let change: Void = lab.app.db.transaction { tx in
                _ = try await volume.lockAndRefresh(on: tx)
                ready.yield()
                try await Task.sleep(for: .milliseconds(500))
                volume.generation += 1
                try await volume.save(on: tx)
            }
            for await _ in locked { break }
            await expectConflict("has not been applied yet") { _ = try await lab.start() }
            try await change
            #expect(try await VMMigration.query(on: lab.app.db).count() == 0)
            #expect(await lab.reservedOnTarget() == 0)
        }
    }

    @Test("Cleaning up after one move leaves the next one's reservation alone")
    func reservationsAreSeparate() async throws {
        try await withLab { lab in
            let first = try await lab.start()
            try await lab.report(lab.source, first, .retained, vmStatus: .running, holdsVolume: true)
            #expect(await lab.reservedOnTarget() == 0)
            _ = try await lab.start()
            await lab.service.settleReservation(try await lab.current(first))
            #expect(await lab.reservedOnTarget() == 2)
        }
    }

    @Test("A source that still has to clean up is kept while it is online, and no longer")
    func unsettledSource() async throws {
        try await withLab { lab in
            let migration = try await lab.start()
            try await lab.report(lab.target, migration, .arrived, vmStatus: .running, holdsVolume: true)
            await lab.service.sweep(at: .testing(Date().addingTimeInterval(3_600)))
            #expect(try await lab.current(migration).status == .succeeded)
            let source = try #require(await Agent.find(UUID(uuidString: lab.source), on: lab.app.db))
            await expectConflict("Wait for the moves") {
                try await VMMigration.requireNoneActive(on: source, before: "deregistering it", db: lab.app.db)
            }
            source.lastHeartbeat = Date().addingTimeInterval(-3_600)
            try await source.save(on: lab.app.db)
            try await VMMigration.requireNoneActive(on: source, before: "deregistering it", db: lab.app.db)
        }
    }

    // MARK: - API

    @Test("The API starts, shows and cancels a move")
    func apiRoundTrip() async throws {
        try await withLab { lab in
            let vmPath = "/api/vms/\(try lab.vmID)"
            func authorize(_ req: inout TestingHTTPRequest) {
                req.headers.bearerAuthorization = BearerAuthorization(token: lab.fixture.token)
            }
            var started: VMMigrationResponse?
            try await lab.app.test(.POST, "\(vmPath)/migrate") { req in
                authorize(&req)
            } afterResponse: { response async throws in
                #expect(response.status == .accepted, "\(response.body.string)")
                started = try response.content.decode(VMMigrationResponse.self)
            }
            let migration = try #require(started)
            #expect(migration.status == .running)
            #expect(migration.targetAgentId.uuidString == lab.target)
            #expect(migration.requestedById == lab.user.id)

            try await lab.app.test(.GET, "\(vmPath)/migrations") { req in
                authorize(&req)
            } afterResponse: { response async throws in
                let page = try response.content.decode(PagedResponse<VMMigrationResponse>.self)
                #expect(page.items.map(\.id) == [migration.id])
            }
            try await lab.app.test(.POST, "\(vmPath)/migrations/\(migration.id)/cancel") { req in
                authorize(&req)
            } afterResponse: { response async throws in
                #expect(response.status == .accepted)
                #expect(try response.content.decode(VMMigrationResponse.self).status == .cancelling)
            }
            try await lab.app.test(.GET, "\(vmPath)/migrations/\(migration.id)") { req in
                authorize(&req)
            } afterResponse: { response async throws in
                #expect(try response.content.decode(VMMigrationResponse.self).status == .cancelling)
            }
            try await lab.app.test(.GET, "\(vmPath)/migrations/\(UUID())") { req in
                authorize(&req)
            } afterResponse: { response in
                #expect(response.status == .notFound)
            }
        }
    }

    @Test("An operator may move a VM and a viewer may only watch; vouching for a host takes more than either")
    func permissions() async throws {
        try await withLab { lab in
            func token(_ role: IAMRole) async throws -> String {
                let user = try await lab.builder.createUser(
                    username: "move-\(role.rawValue)", email: "move-\(role.rawValue)@example.com")
                try await lab.builder.addUserToOrganization(user: user, organization: lab.fixture.organization)
                try await RoleBindingService.grant(
                    principalType: .user, principalID: user.requireID(), role: role, nodeType: .project,
                    nodeID: lab.fixture.project.requireID(), createdBy: nil, on: lab.app.db)
                return try await user.generateAPIKey(on: lab.app.db)
            }
            func expect(
                _ status: HTTPStatus, _ token: String, _ method: HTTPMethod, _ path: String,
                body: [String: Bool]? = nil, sourceLocation: SourceLocation = #_sourceLocation
            ) async throws {
                try await lab.app.test(method, path) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    if let body { try req.content.encode(body) }
                } afterResponse: { response in
                    #expect(
                        response.status == status, "\(method) \(path): \(response.body.string)",
                        sourceLocation: sourceLocation)
                }
            }
            let vmPath = "/api/vms/\(try lab.vmID)"
            let (viewer, oper) = (try await token(.viewer), try await token(.operator))
            try await expect(.forbidden, viewer, .POST, "\(vmPath)/migrate")
            try await expect(.accepted, oper, .POST, "\(vmPath)/migrate")
            try await expect(.ok, viewer, .GET, "\(vmPath)/migrations")
            let migration = try #require(await VMMigration.active(forVM: lab.vmID, on: lab.app.db))
            let cancel = "\(vmPath)/migrations/\(try migration.requireID())/cancel"
            try await expect(.forbidden, viewer, .POST, cancel)
            try await expect(.forbidden, oper, .POST, cancel, body: ["targetIsGone": true])
            #expect(try await lab.current(migration).status == .running)
            try await expect(.accepted, oper, .POST, cancel)
        }
    }

    // MARK: - Eligibility

    @Test("A VM that cannot move says why")
    func ineligibleVMs() async throws {
        let cases: [(String, @Sendable (VM, Volume, any Database) async throws -> Void)] = [
            ("not running", { vm, _, _ in vm.setStatus(.shutdown) }),
            ("not been applied", { vm, _, _ in vm.generation = 2 }),
            ("TPM", { vm, _, _ in vm.tpmEnabled = true }),
            ("kernel file", { vm, _, _ in vm.kernelPath = "/boot/vmlinuz" }),
            ("only QEMU", { vm, _, _ in vm.hypervisorType = .firecracker }),
            (
                "not in a Ceph pool",
                { _, volume, db in volume.$pool.id = try await StoragePool.defaultPool(on: db).requireID() }
            ),
            ("volume 'root' has not been applied", { _, volume, _ in volume.generation = 2 }),
        ]
        try await withLab { lab in
            for (reason, change) in cases {
                let (vm, volume) = (try await lab.currentVM(), try await lab.currentVolume())
                try await change(vm, volume, lab.app.db)
                try await vm.save(on: lab.app.db)
                try await volume.save(on: lab.app.db)
                await expectConflict(reason) { _ = try await lab.start() }
                try await self.restore(lab)
            }
            // Nothing above left anything behind that would block a move.
            _ = try await lab.start()
        }
    }

    private func restore(_ lab: Lab) async throws {
        let (vm, volume) = (try await lab.currentVM(), try await lab.currentVolume())
        vm.setStatus(.running)
        vm.generation = 1
        vm.tpmEnabled = false
        vm.kernelPath = nil
        vm.hypervisorType = .qemu
        volume.$pool.id = lab.volume.$pool.id
        volume.generation = 1
        try await vm.save(on: lab.app.db)
        try await volume.save(on: lab.app.db)
    }

    @Test("A host that cannot take the VM is never chosen, and is refused by name")
    func unsuitableTargets() async throws {
        try await withLab { lab in
            let siteID = try lab.site.requireID()
            await expectConflict("already runs there") { _ = try await lab.start(to: lab.source) }

            let otherCPU = try await Self.registerHost(
                "other-cpu", on: lab.app, builder: lab.builder, siteID: siteID, cpuModel: "Xeon 6")
            await expectConflict("CPU model") { _ = try await lab.start(to: otherCPU) }
            let closed = try await Self.registerHost(
                "closed", on: lab.app, builder: lab.builder, siteID: siteID, endpoint: nil)
            await expectConflict("not enabled") { _ = try await lab.start(to: closed) }
            let noCeph = try await Self.registerHost(
                "no-ceph", on: lab.app, builder: lab.builder, siteID: siteID, ceph: false)
            await expectConflict("Ceph pool") { _ = try await lab.start(to: noCeph) }
            let elsewhere = try await lab.builder.createSite(
                name: "Elsewhere", organizationScope: .organization(try lab.fixture.organization.requireID()))
            let remote = try await Self.registerHost(
                "remote", on: lab.app, builder: lab.builder, siteID: try elsewhere.requireID())
            await expectConflict("another site") { _ = try await lab.start(to: remote) }

            #expect(try await lab.start().targetAgentID.uuidString == lab.target)
        }
    }

    @Test("A VM with a portable CPU moves to another model of the same vendor that offers it")
    func portableCPU() async throws {
        try await withLab { lab in
            let siteID = try lab.site.requireID()
            lab.vm.cpuType = .portable(.v3)
            try await lab.vm.save(on: lab.app.db)
            // The host with the same CPU has an agent that predates CPU types.
            await expectConflict("CPU type 'x86-64-v3'") { _ = try await lab.start(to: lab.target) }

            let old = try await Self.registerHost(
                "old", on: lab.app, builder: lab.builder, siteID: siteID, cpuTypes: ["x86-64-v2"])
            await expectConflict("CPU type 'x86-64-v3'") { _ = try await lab.start(to: old) }
            let intel = try await Self.registerHost(
                "intel", on: lab.app, builder: lab.builder, siteID: siteID, cpuModel: "Xeon 6",
                cpuVendor: "GenuineIntel", cpuTypes: ["x86-64-v2", "x86-64-v3"])
            await expectConflict("another vendor") { _ = try await lab.start(to: intel) }
            // Emulation builds the same level from another QEMU model.
            let emulated = try await Self.registerHost(
                "emulated", on: lab.app, builder: lab.builder, siteID: siteID, cpuTypes: ["x86-64-v3"],
                accelerated: false)
            await expectConflict("hardware acceleration") { _ = try await lab.start(to: emulated) }

            let milan = try await Self.registerHost(
                "milan", on: lab.app, builder: lab.builder, siteID: siteID, cpuModel: "EPYC 7763",
                cpuTypes: ["x86-64-v2", "x86-64-v3"])
            #expect(try await lab.start().targetAgentID.uuidString == milan)
        }
    }

    @Test("Two attempts at once start one move")
    func concurrentStarts() async throws {
        try await withLab { lab in
            let results = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<2 { group.addTask { (try? await lab.start()) != nil } }
                return await group.reduce(into: []) { $0.append($1) }
            }
            #expect(results.filter { $0 }.count == 1)
            let started = try await VMMigration.query(on: lab.app.db).count()
            #expect(started == 1)
            #expect(await lab.reservedOnTarget() == 2)
        }
    }
}
