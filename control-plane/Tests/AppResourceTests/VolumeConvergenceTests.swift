import Testing
import Vapor
import Fluent
import SQLKit
import VaporTesting
import StratoShared
import AppTestSupport
@testable import App

/// Volumes on the reconciliation loop, end to end (ADR 0001 stage 5, STR-148).
///
/// Three properties this suite exists to pin, because each is an argument the
/// conversion rests on rather than something the type system enforces:
///
/// * a mutation is *accepted*, not performed — 202 with a bumped
///   `targetGeneration` and a `resource_events` row, and no imperative RPC;
/// * a volume's row is removed only when its agent stops listing it, so a
///   delete can be re-driven indefinitely without ever orphaning bytes;
/// * an observed report that says *nothing* about volumes deletes nothing.
@Suite("Volume Convergence Tests", .serialized, .postgresFixture)
final class VolumeConvergenceTests {

    private func withVolumeApp(
        _ test: (Application, TestDataBuilder, User, Project) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "convuser",
                email: "conv@example.com",
                displayName: "Convergence User",
                isSystemAdmin: true
            )
            let org = try await builder.createOrganization(name: "Conv Org")
            let project = try await builder.createProject(
                name: "Conv Project", description: "Volume convergence", organization: org)

            try await test(app, builder, user, project)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private func registerAgent(
        app: Application, named name: String, protocolMajor: Int = Int(AgentProtocolCompatibility.major)
    ) async throws -> String {
        try await TestDataBuilder(db: app.db).registerAgent(
            on: app, named: name, hostname: "\(name).test", protocolMajor: protocolMajor)
    }

    @discardableResult
    private func makeVolume(
        on app: Application,
        user: User,
        project: Project,
        agentId: String?,
        name: String = "vol",
        size: Int64 = 10 << 30,
        status: VolumeStatus = .available,
        desired: DesiredVolumeStatus = .present,
        generation: Int64 = 1,
        observedGeneration: Int64 = 1,
        blockMode: VolumeBlockMode = .conservative,
        storagePath: String? = "/var/lib/strato/volumes/v/volume.qcow2"
    ) async throws -> Volume {
        let volume = Volume(
            name: name,
            description: "",
            projectID: project.id!, environment: "development",
            size: size,
            status: status,
            createdByID: user.id!,
            blockMode: blockMode
        )
        volume.desiredStatus = desired
        volume.generation = generation
        volume.observedGeneration = observedGeneration
        try await volume.save(on: app.db)
        try await placeVolume(
            volume,
            on: agentId,
            at: storagePath,
            state: storagePath == nil ? .provisioning : .healthy,
            using: app.db
        )
        return volume
    }

    private func report(
        agentId: String, volumes: [ObservedVolumeState]?
    ) -> ObservedStateReport {
        ObservedStateReport(
            agentId: agentId,
            vms: [],
            resources: AgentResources(
                totalCPU: 16, availableCPU: 16,
                totalMemory: 1 << 34, availableMemory: 1 << 34,
                totalDisk: 1 << 40, availableDisk: 1 << 40
            ),
            volumes: volumes
        )
    }

    // MARK: - Assembly

    @Test("A volume placed on an agent rides that agent's sync")
    func volumeIsAssembledForItsAgent() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "assemble-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId, size: 20 << 30)

            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)
            let entry = try #require(message.volumes.values.first)
            #expect(entry.volumeID == volume.id?.uuidString)
            #expect(entry.sizeBytes == 20 << 30)
            #expect(entry.format == "qcow2")
            #expect(entry.desiredStatus == .present)
            #expect(!entry.hasAttachment)
            // Neither the pool nor the path travels: placement is expressed by
            // whose sync the entry is on, and the agent owns path layout.
            #expect(!entry.hasSource)
        }
    }

    @Test("Requested block mode rides the volume desired-state entry")
    func blockModeIsAssembledForItsAgent() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "block-mode-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                blockMode: .direct)

            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)
            let entry = try #require(message.volumes.values.first { $0.volumeID == volume.id?.uuidString })
            #expect(entry.blockMode == .direct)
        }
    }

    @Test("A desired attachment is projected from the VM link, not the status")
    func attachmentIsProjectedFromTheVMLink() async throws {
        try await withVolumeApp { app, builder, user, project in
            let agentId = try await registerAgent(app: app, named: "attach-agent")
            let vm = try await builder.createVM(name: "attach-vm", project: project)
            vm.hypervisorId = agentId
            try await vm.save(on: app.db)

            let boot = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId, name: "attach-boot")
            boot.$vm.id = vm.id
            boot.volumeType = .boot
            boot.deviceName = "disk0"
            boot.bootOrder = 0
            try await boot.save(on: app.db)

            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId)
            volume.$vm.id = vm.id
            volume.deviceName = "disk1"
            volume.readonly = true
            volume.bootOrder = 2
            // Deliberately *not* `.attached`: the projection must read the
            // desired attachment, or the two projections of one fact (this and
            // `VMSpec.volumes`) can disagree.
            volume.status = .available
            try await volume.save(on: app.db)

            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)
            let attachment = try #require(
                message.volumes.values.first { $0.volumeID == volume.id?.uuidString }?.attachment)
            #expect(attachment.vmID == vm.id?.uuidString)
            #expect(attachment.deviceName == "disk1")
            #expect(attachment.readonly)
            #expect(attachment.bootOrder == 2)
        }
    }

    @Test("Only the VM host receives a replicated volume's attachment intent")
    func attachmentIsScopedToVMPlacement() async throws {
        try await withVolumeApp { app, builder, user, project in
            let vmAgentID = try await registerAgent(app: app, named: "attachment-vm-host")
            let storageOnlyAgentID = try await registerAgent(app: app, named: "attachment-storage-only")
            let vm = try await builder.createVM(name: "attachment-target", project: project)
            vm.hypervisorId = vmAgentID
            try await vm.save(on: app.db)

            let boot = try await makeVolume(
                on: app, user: user, project: project, agentId: vmAgentID,
                name: "attachment-target-boot")
            boot.$vm.id = vm.id
            boot.volumeType = .boot
            boot.deviceName = "disk0"
            boot.bootOrder = 0
            try await boot.save(on: app.db)

            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: vmAgentID)
            try await placeVolume(volume, on: storageOnlyAgentID, using: app.db)
            volume.$vm.id = vm.id
            volume.deviceName = "disk1"
            try await volume.save(on: app.db)

            let vmHostMessage = try await app.desiredStateAssembler.assemble(agentId: vmAgentID)
            let vmHostEntry = try #require(vmHostMessage.volumes.values.first { $0.volumeID == volume.id?.uuidString })
            #expect(vmHostEntry.attachment.vmID == vm.id?.uuidString)

            let storageOnlyMessage = try await app.desiredStateAssembler.assemble(
                agentId: storageOnlyAgentID)
            let storageOnlyEntry = try #require(
                storageOnlyMessage.volumes.values.first { $0.volumeID == volume.id?.uuidString })
            #expect(!storageOnlyEntry.hasAttachment)
        }
    }

    @Test("A clone's source rides the entry as a create strategy")
    func cloneSourceIsACreateStrategy() async throws {
        try await withVolumeApp { app, builder, user, project in
            let agentId = try await registerAgent(app: app, named: "clone-agent")
            let source = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId, name: "clone-source",
                status: .attached)
            let sourceVM = try await builder.createVM(name: "clone-source-vm", project: project)
            source.$vm.id = sourceVM.id
            source.deviceName = "disk1"
            try await source.save(on: app.db)
            let clone = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId, name: "clone-target",
                status: .creating, observedGeneration: 0)
            clone.$sourceVolume.id = source.id
            try await clone.save(on: app.db)

            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)
            let entry = try #require(message.volumes.values.first { $0.volumeID == clone.id?.uuidString })
            #expect(entry.source.kind == DesiredVolumeSource.clone)
            #expect(entry.source.sourceVolumeID == source.id?.uuidString)
            #expect(entry.source.sourceVmID == sourceVM.id?.uuidString)
        }
    }

    @Test("An unavailable create source never becomes a blank disk", arguments: ["image", "pending", "clone"])
    func requiredSourceDisappears(kind: String) async throws {
        try await withVolumeApp { app, builder, user, project in
            let agent = try await registerAgent(app: app, named: "source-agent")
            let target = try await makeVolume(
                on: app, user: user, project: project, agentId: agent, status: .creating,
                observedGeneration: 0, storagePath: nil)
            let image = try await builder.createImage(project: project, uploadedBy: user)
            target.$sourceImage.id = image.id
            if kind == "clone" {
                let source = try await makeVolume(
                    on: app, user: user, project: project, agentId: agent, name: "original")
                target.$sourceVolume.id = source.id
                try await target.save(on: app.db)
                try await source.delete(on: app.db)
            } else {
                try await target.save(on: app.db)
                if kind == "pending" {
                    image.status = .pending
                    try await image.save(on: app.db)
                } else {
                    try await image.delete(on: app.db)
                }
            }
            let message = try await app.desiredStateAssembler.assemble(agentId: agent)
            let entry = try #require(message.volumes.values.first { $0.volumeID == target.id?.uuidString })
            #expect(entry.hasSource)
            #expect(entry.source.kind == DesiredVolumeSource.clone)
            #expect(!entry.source.hasSourceVolumeID)
            #expect(!entry.source.hasSnapshotExportID)
        }
    }

    // MARK: - Ingesting the observed report

    @Test("An observed volume settles its status, attachment, and replica")
    func observedVolumeSettles() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "observe-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                status: .creating, observedGeneration: 0, storagePath: nil)
            let volumeID = try #require(volume.id)
            #expect(
                await app.coordination.reserveCapacity(
                    agentId: agentId,
                    vmId: VolumeService.volumeReservationID(volumeID),
                    amounts: ReservationAmounts(cpu: 0, memory: 0, disk: volume.size),
                    capacity: ReservationAmounts(cpu: 0, memory: 0, disk: 1 << 40)))

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: agentId,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true,
                            attachment: .file(path: "/agent/chosen/path.qcow2", format: .qcow2),
                            observedGeneration: 1)
                    ]))

            let settled = try await #require(try await Volume.find(volumeID, on: app.db))
            #expect(settled.status == .available)
            #expect(settled.observedGeneration == 1)
            #expect(settled.conditions.converged)

            let replica = try await VolumeReplica.query(on: app.db)
                .filter(\.$volume.$id == volumeID).first()
            #expect(
                replica?.diskAttachment
                    == .file(path: "/agent/chosen/path.qcow2", format: .qcow2))
            #expect(replica?.state == .healthy)
            #expect(replica?.generation == 1)
            let remainingReservation = await app.coordination.activeReservations(agentIds: [agentId])
            #expect(remainingReservation[agentId] == .zero)
        }
    }

    @Test("An agent's applied block policy is persisted without treating silence as removal")
    func appliedBlockPolicyIsRecorded() async throws {
        try await withVolumeApp { app, builder, user, project in
            let agentId = try await registerAgent(app: app, named: "block-policy-agent")
            let vm = try await builder.createVM(name: "block-policy-target", project: project)
            vm.hypervisorId = agentId
            try await vm.save(on: app.db)
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                generation: 2, observedGeneration: 1, blockMode: .direct)
            volume.$vm.id = vm.id
            volume.deviceName = "disk1"
            try await volume.save(on: app.db)
            let policy = AppliedBlockDevicePolicy(
                active: true, requestedMode: .direct,
                cacheMode: BlockDeviceCacheMode.none, ioMode: .ioUring,
                discard: true, nonRotational: true, queueCount: 8)

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: agentId,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: try volume.requireID(), present: true,
                            attachment: .file(
                                path: "/var/lib/strato/volumes/v/volume.qcow2",
                                format: .qcow2),
                            attachedVMId: vm.id, observedGeneration: 2,
                            blockPolicy: policy)
                    ]))
            var stored = try #require(try await Volume.find(volume.id, on: app.db))
            #expect(stored.appliedBlockPolicy == policy)

            // Nil is a legacy agent's silence, not an explicit fallback.
            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: agentId,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: try volume.requireID(), present: true,
                            attachment: .file(
                                path: "/var/lib/strato/volumes/v/volume.qcow2",
                                format: .qcow2),
                            attachedVMId: vm.id, observedGeneration: 2,
                            blockPolicy: nil)
                    ]))
            stored = try #require(try await Volume.find(volume.id, on: app.db))
            #expect(stored.appliedBlockPolicy == policy)
        }
    }

    @Test("A storage-only replica cannot overwrite the attachment host's block policy")
    func appliedBlockPolicyIsScopedToAttachmentHost() async throws {
        try await withVolumeApp { app, builder, user, project in
            let vmAgentID = try await registerAgent(app: app, named: "block-policy-vm-host")
            let storageOnlyAgentID = try await registerAgent(
                app: app, named: "block-policy-storage-only")
            let vm = try await builder.createVM(name: "block-policy-vm", project: project)
            vm.hypervisorId = vmAgentID
            try await vm.save(on: app.db)

            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: vmAgentID,
                blockMode: .direct)
            try await placeVolume(volume, on: storageOnlyAgentID, using: app.db)
            volume.$vm.id = vm.id
            volume.deviceName = "disk1"
            try await volume.save(on: app.db)
            let volumeID = try volume.requireID()
            let active = AppliedBlockDevicePolicy(
                active: true, requestedMode: .direct,
                cacheMode: BlockDeviceCacheMode.none, ioMode: .ioUring,
                discard: true, queueCount: 4)
            let inactive = AppliedBlockDevicePolicy.inactive(requestedMode: .direct)

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: vmAgentID,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true,
                            attachment: .file(path: "/vm-host/volume.qcow2", format: .qcow2),
                            attachedVMId: vm.id, observedGeneration: 1,
                            blockPolicy: active)
                    ]))
            var stored = try #require(try await Volume.find(volumeID, on: app.db))
            #expect(stored.attachedAgentId == vmAgentID)
            #expect(stored.appliedBlockPolicy == active)

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: storageOnlyAgentID,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true,
                            attachment: .file(
                                path: "/storage-only/volume.qcow2", format: .qcow2),
                            observedGeneration: 1, blockPolicy: inactive)
                    ]))
            stored = try #require(try await Volume.find(volumeID, on: app.db))
            #expect(stored.attachedAgentId == vmAgentID)
            #expect(stored.appliedBlockPolicy == active)

            // Exercise the same desired-state transition as the detach endpoint.
            VolumeAttachmentService.clearAttachment(
                stored,
                at: try await ClusterClock.read(on: app.db),
                preservingObservedOwner: true)
            try await stored.save(on: app.db)
            await app.agentMaintenance.sweepStrandedVolumeAttachments()
            stored = try #require(try await Volume.find(volumeID, on: app.db))
            #expect(stored.attachedAgentId == vmAgentID)
            #expect(stored.appliedBlockPolicy == active)

            // The attachment owner remains authoritative for its own detach.
            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: vmAgentID,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true,
                            attachment: .file(path: "/vm-host/volume.qcow2", format: .qcow2),
                            observedGeneration: 1, blockPolicy: inactive)
                    ]))
            stored = try #require(try await Volume.find(volumeID, on: app.db))
            #expect(stored.attachedAgentId == nil)
            #expect(stored.appliedBlockPolicy == inactive)
        }
    }

    @Test("A typed attachment is persisted and echoed into the VM spec verbatim")
    func typedAttachmentRoundTripsThroughControlPlane() async throws {
        try await withVolumeApp { app, builder, user, project in
            let agentId = try await registerAgent(app: app, named: "typed-attachment-agent")
            let vm = try await builder.createVM(name: "typed-attachment-vm", project: project)
            vm.hypervisorId = agentId
            try await vm.save(on: app.db)

            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                name: "typed-attachment-root", status: .creating, observedGeneration: 0,
                storagePath: nil)
            volume.$vm.id = try vm.requireID()
            volume.volumeType = .boot
            volume.deviceName = "disk0"
            volume.bootOrder = 0
            try await volume.save(on: app.db)
            let volumeID = try volume.requireID()
            let attachment = DiskAttachment.rbd(
                pool: "volumes", image: volumeID.uuidString, namespace: "project",
                user: "project",
                monEndpoints: ["v2:10.0.0.10:3300", "v2:10.0.0.11:3300"],
                clusterId: UUID(), credentialId: UUID(),
                configPath: "/etc/ceph/strato-test.conf")

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: agentId,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true, attachment: attachment,
                            observedGeneration: 1)
                    ]))

            let replica = try #require(
                try await VolumeReplica.query(on: app.db)
                    .filter(\.$volume.$id == volumeID).first())
            #expect(replica.diskAttachment == attachment)

            let desired = try await app.desiredStateAssembler.assemble(agentId: agentId)
            let vmEntry = try #require(desired.vms.values.first { $0.vmID == vm.id?.uuidString })
            #expect(vmEntry.spec.volumes.values.first?.attachment == attachment)
        }
    }

    @Test("The replica migration preserves a legacy file path and infers its format")
    func legacyDatasetPathMigration() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "legacy-attachment-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                storagePath: "/var/lib/strato/volumes/legacy/volume.raw")
            let volumeID = try volume.requireID()
            let migration = ReplaceVolumeReplicaDatasetPath()

            // Reconstruct the preserved pre-STR-154 schema, then exercise the
            // forward migration rather than merely testing the new model.
            try await migration.revert(on: app.db)
            try await migration.prepare(on: app.db)

            let replica = try #require(
                try await VolumeReplica.query(on: app.db)
                    .filter(\.$volume.$id == volumeID).first())
            #expect(
                replica.diskAttachment
                    == .file(
                        path: "/var/lib/strato/volumes/legacy/volume.raw", format: .raw))
        }
    }

    @Test("Logical convergence waits for every required replica and preserves peer failures")
    func logicalConvergenceAggregatesReplicas() async throws {
        try await withVolumeApp { app, _, user, project in
            let firstAgentID = try await registerAgent(app: app, named: "converge-replica-a")
            let secondAgentID = try await registerAgent(app: app, named: "converge-replica-b")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: firstAgentID,
                generation: 2, observedGeneration: 1)
            try await placeVolume(volume, on: secondAgentID, using: app.db)
            let volumeID = try volume.requireID()

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: firstAgentID,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true,
                            attachment: .file(path: "/replica-a", format: .qcow2),
                            observedGeneration: 2)
                    ]))

            var stored = try #require(try await Volume.find(volumeID, on: app.db))
            #expect(stored.observedGeneration == 1)
            #expect(!stored.conditions.converged)
            #expect(stored.convergencePhase == "waiting for replicas")

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: secondAgentID,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true,
                            attachment: .file(path: "/replica-b", format: .qcow2),
                            observedGeneration: 2, lastError: "replica write failed",
                            failedGeneration: 2)
                    ]))

            stored = try #require(try await Volume.find(volumeID, on: app.db))
            #expect(stored.observedGeneration == 1)
            #expect(stored.conditions.degraded?.reason == "replica write failed")

            // A heartbeat from the already-settled peer cannot erase another
            // required replica's failure.
            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: firstAgentID,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true,
                            attachment: .file(path: "/replica-a", format: .qcow2),
                            observedGeneration: 2)
                    ]))
            stored = try #require(try await Volume.find(volumeID, on: app.db))
            #expect(stored.conditions.degraded?.reason == "replica write failed")
            #expect(!stored.conditions.converged)

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: secondAgentID,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true,
                            attachment: .file(path: "/replica-b", format: .qcow2),
                            observedGeneration: 2)
                    ]))
            stored = try #require(try await Volume.find(volumeID, on: app.db))
            #expect(stored.observedGeneration == 2)
            #expect(stored.conditions.converged)
            #expect(stored.conditions.degraded == nil)
        }
    }

    @Test("A reported attachment settles the volume as attached")
    func observedAttachmentSettles() async throws {
        try await withVolumeApp { app, builder, user, project in
            let agentId = try await registerAgent(app: app, named: "observe-attach-agent")
            let vm = try await builder.createVM(name: "observed-vm", project: project)
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                status: .available, generation: 2, observedGeneration: 1)
            volume.$vm.id = vm.id
            volume.deviceName = "disk1"
            try await volume.save(on: app.db)
            let volumeID = try #require(volume.id)

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: agentId,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true,
                            attachment: .file(path: "/p", format: .qcow2),
                            attachedVMId: vm.id, observedGeneration: 2,
                            // An attached disk confirms uncapped I/O explicitly; nil is silence.
                            ioLimits: VolumeIOLimits())
                    ]))

            let settled = try await #require(try await Volume.find(volumeID, on: app.db))
            #expect(settled.status == .attached)
            #expect(settled.attachedAgentId == agentId)
            #expect(settled.conditions.converged)
        }
    }

    @Test("A reported convergence failure degrades the volume with its reason")
    func observedFailureDegrades() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "failing-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                status: .creating, generation: 3, observedGeneration: 0, storagePath: nil)
            let volumeID = try #require(volume.id)
            let reservation = ReservationAmounts(cpu: 0, memory: 0, disk: volume.size)
            #expect(
                await app.coordination.reserveCapacity(
                    agentId: agentId,
                    vmId: VolumeService.volumeReservationID(volumeID),
                    amounts: reservation,
                    capacity: reservation))

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: agentId,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: false, observedGeneration: 0,
                            lastError: "no space left on device", failedGeneration: 3,
                            failureClassification: .transient)
                    ]))

            let degraded = try await #require(try await Volume.find(volumeID, on: app.db))
            #expect(degraded.status == .error)
            #expect(degraded.conditions.degraded?.reason == "no space left on device")
            #expect(degraded.conditions.degraded?.sinceGeneration == 3)
            #expect(
                await app.coordination.activeReservations(agentIds: [agentId])[agentId]
                    == reservation)
        }
    }

    @Test("Only a current terminal create failure releases a volume reservation")
    func terminalCreateFailureReleasesReservation() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "terminal-create-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                status: .creating, generation: 3, observedGeneration: 0, storagePath: nil)
            let volumeID = try #require(volume.id)
            let reservation = ReservationAmounts(cpu: 0, memory: 0, disk: volume.size)
            #expect(
                await app.coordination.reserveCapacity(
                    agentId: agentId,
                    vmId: VolumeService.volumeReservationID(volumeID),
                    amounts: reservation,
                    capacity: reservation))

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: agentId,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: false, observedGeneration: 0,
                            lastError: "stale permanent failure", failedGeneration: 2,
                            failureClassification: .permanent)
                    ]))
            #expect(
                await app.coordination.activeReservations(agentIds: [agentId])[agentId]
                    == reservation)

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: agentId,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: false, observedGeneration: 0,
                            lastError: "unsupported image", failedGeneration: 3,
                            failureClassification: .permanent)
                    ]))
            #expect(
                await app.coordination.activeReservations(agentIds: [agentId])[agentId] == .zero)
        }
    }

    @Test("A stale volume failure cannot overwrite a newer deletion")
    func staleFailureCannotOverwriteDelete() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "stale-volume-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                status: .creating, generation: 10, observedGeneration: 9, storagePath: nil)
            volume.convergenceDeadline = Date().addingTimeInterval(120)
            try await volume.save(on: app.db)
            let volumeID = try #require(volume.id)
            let stale = try #require(try await Volume.find(volumeID, on: app.db))
            let deleteCopy = try #require(try await Volume.find(volumeID, on: app.db))

            let accepted = try await app.resourceMutation.accept(
                .delete, on: deleteCopy, actor: .user(try user.requireID()),
                dispatch: .directResolution { _ in }, on: app.db, app: app
            ) { db in
                try await ResourceFinalizerService.stampForDeletion(deleteCopy, on: db)
                deleteCopy.setDesiredStatus(.absent)
            }
            #expect(accepted.targetGeneration == 11)

            let outcome = try await ResourceConvergence.recordFailure(
                stale, mutation: .resize, reason: "obsolete resize failure",
                telemetryReason: "convergence_failed", on: app.db)
            #expect(outcome == .superseded(actualGeneration: 11))

            let stored = try #require(try await Volume.find(volumeID, on: app.db))
            #expect(stored.generation == 11)
            #expect(stored.desiredStatus == .absent)
            #expect(stored.convergenceDeadline != nil)
            #expect(stored.errorMessage == nil)
            #expect(stored.failedGeneration == nil)

            await app.backgroundTasks.drain(timeout: .seconds(10))
        }
    }

    /// The STR-191 shape, which the test above does not reach: there the agent
    /// had never applied generation 3, so `converged` was false on the
    /// generation clause alone. Here it *has* — a resize planned at a generation
    /// an earlier work item already applied — and only the failure clause keeps
    /// the two conditions from both answering.
    @Test("A resize that fails at an already-applied generation un-converges the volume")
    func failureAtAppliedGenerationUnconverges() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "drift-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                status: .available, generation: 3, observedGeneration: 3)
            let volumeID = try #require(volume.id)

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: agentId,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true,
                            attachment: .file(path: "/p", format: .qcow2),
                            observedGeneration: 3,
                            lastError: "no space left on device", failedGeneration: 3)
                    ]))

            let degraded = try await #require(try await Volume.find(volumeID, on: app.db))
            #expect(!degraded.conditions.converged)
            #expect(degraded.conditions.degraded?.sinceGeneration == 3)

            // …and the bytes are still at rest, so the two verbs that copy them
            // keep working. Gating those on convergence would lock the volume out
            // permanently: nothing clears a failed resize's generation.
            #expect(degraded.bytesAtRest)
            #expect(degraded.canSnapshot(in: .local))
            #expect(degraded.canClone)
        }
    }

    /// `deviceName` is the *desired* slot, read straight back out by the
    /// assembler. An observation that disagrees must not overwrite it: doing so
    /// would replace what the user asked for with what the agent happens to
    /// have, and — being a bare field write with no generation bump — would do
    /// it without the agent ever noticing the goalposts moved. The disagreement
    /// is the loop working; the agent plans detach-then-attach to correct it.
    @Test("A reported device name never overwrites the desired slot")
    func reportedDeviceNameDoesNotOverwriteDesire() async throws {
        try await withVolumeApp { app, builder, user, project in
            let agentId = try await registerAgent(app: app, named: "slot-agent")
            let vm = try await builder.createVM(name: "slot-vm", project: project)
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                status: .available, generation: 2, observedGeneration: 1)
            volume.$vm.id = vm.id
            volume.deviceName = "disk1"
            try await volume.save(on: app.db)
            let volumeID = try #require(volume.id)

            _ = try await app.observedStateApplier.apply(
                report(
                    agentId: agentId,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true,
                            attachment: .file(path: "/p", format: .qcow2),
                            attachedVMId: vm.id, observedGeneration: 2)
                    ]))

            let after = try await #require(try await Volume.find(volumeID, on: app.db))
            #expect(after.deviceName == "disk1")
            #expect(after.generation == 2)
        }
    }

    /// Full-list omission is how a deletion is confirmed — and the only way.
    @Test("Omitting a terminating volume clears its finalizer and reaps the row")
    func omissionConfirmsDeletion() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "reap-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                desired: .absent, generation: 2, observedGeneration: 1)
            volume.finalizers = [ResourceFinalizer.agentAbsent.rawValue]
            try await volume.save(on: app.db)
            let volumeID = try #require(volume.id)
            let reservation = ReservationAmounts(cpu: 0, memory: 0, disk: volume.size)
            #expect(
                await app.coordination.reserveCapacity(
                    agentId: agentId,
                    vmId: VolumeService.volumeReservationID(volumeID),
                    amounts: reservation,
                    capacity: reservation))

            _ = try await app.observedStateApplier.apply(report(agentId: agentId, volumes: []))

            #expect(try await Volume.find(volumeID, on: app.db) == nil)
            #expect(
                await app.coordination.activeReservations(agentIds: [agentId])[agentId] == .zero)
            // The reap appends the terminal event a client polling the façade
            // with its `mutationId` is waiting for.
            let terminal = try await ResourceEvent.latest(
                .completed, resourceKind: .volume, resourceID: volumeID, on: app.db)
            #expect(terminal != nil)
        }
    }

    @Test("A terminating volume waits for inactive physical replicas")
    func physicalReplicaOmissionWaitsForInactiveCopy() async throws {
        try await withVolumeApp { app, _, user, project in
            let firstAgentID = try await registerAgent(app: app, named: "reap-replica-a")
            let secondAgentID = try await registerAgent(app: app, named: "reap-replica-b")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: firstAgentID,
                desired: .absent, generation: 2, observedGeneration: 1)
            try await placeVolume(
                volume, on: secondAgentID, at: "/volumes/replica-b.qcow2", state: .faulted,
                using: app.db)
            volume.finalizers = [ResourceFinalizer.agentAbsent.rawValue]
            try await volume.save(on: app.db)
            let volumeID = try volume.requireID()

            let secondDesiredState = try await app.desiredStateAssembler.assemble(
                agentId: secondAgentID)
            #expect(
                secondDesiredState.volumes.values.contains {
                    $0.volumeID == volumeID.uuidString && $0.desiredStatus == .absent
                })
            #expect(
                Set(try await volume.placementAgentIDs(on: app.db))
                    == Set([firstAgentID, secondAgentID]))

            _ = try await app.observedStateApplier.apply(
                report(agentId: firstAgentID, volumes: []))
            #expect(try await Volume.find(volumeID, on: app.db) != nil)
            #expect(try await VolumeService.agentIDs(holding: volume, on: app.db).isEmpty)
            #expect(
                try await VolumeService.agentIDsWithPhysicalReplicas(of: volume, on: app.db)
                    == [secondAgentID])

            _ = try await app.observedStateApplier.apply(
                report(agentId: secondAgentID, volumes: []))
            #expect(try await Volume.find(volumeID, on: app.db) == nil)
        }
    }

    /// The headline safety test of the whole conversion. An agent below wire
    /// v31 omits `volumes` entirely; reading that silence as an authoritative
    /// empty list would reap every terminating volume row it holds and error
    /// every live one.
    @Test("A report with no volumes field deletes nothing and errors nothing")
    func nilVolumesReportIsInert() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "silent-agent")
            let live = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId, name: "live")
            let terminating = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId, name: "terminating",
                desired: .absent, generation: 2, observedGeneration: 1)
            terminating.finalizers = [ResourceFinalizer.agentAbsent.rawValue]
            try await terminating.save(on: app.db)

            _ = try await app.observedStateApplier.apply(report(agentId: agentId, volumes: nil))

            let liveAfter = try await #require(try await Volume.find(live.id, on: app.db))
            #expect(liveAfter.status == .available)
            #expect(try await Volume.find(terminating.id, on: app.db) != nil)
        }
    }

    /// What an agent sends while its Ceph cluster is silent: everything but the
    /// volumes. Read from the wire, because there "unknown" and "none" are only
    /// told apart by whether the field is there.
    @Test("Reports without volumes update the VM and leave its volumes as they were")
    func volumeGapKeepsLastKnownState() async throws {
        try await withVolumeApp { app, builder, user, project in
            let agentId = try await registerAgent(app: app, named: "gap-agent")
            let vm = try await builder.createVM(name: "gap-vm", project: project)
            vm.hypervisorId = agentId
            try await vm.save(on: app.db)
            let vmID = try vm.requireID()
            let attached = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId, name: "attached")
            attached.$vm.id = vmID
            attached.deviceName = "disk1"
            try await attached.save(on: app.db)
            let deleting = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId, name: "deleting",
                desired: .absent, generation: 2, observedGeneration: 1)
            deleting.finalizers = [ResourceFinalizer.agentAbsent.rawValue]
            try await deleting.save(on: app.db)
            let attachedID = try attached.requireID()
            let deletingID = try deleting.requireID()

            func send(_ status: VMStatus, volumes: [ObservedVolumeState]?) async throws {
                var sent = report(agentId: agentId, volumes: volumes)
                sent.vms.values = [ObservedVMState(vmId: vmID, status: status, observedGeneration: vm.generation)]
                let received = try WireProtocol.decodeEnvelope(WireProtocol.encodeEnvelope(sent))
                    .decode(as: ObservedStateReport.self)
                #expect(received.hasVolumes == (volumes != nil))
                _ = try await app.observedStateApplier.apply(received)
            }
            let held = [
                ObservedVolumeState(
                    volumeId: attachedID, present: true, attachment: .file(path: "/a", format: .qcow2),
                    attachedVMId: vmID, observedGeneration: 1),
                ObservedVolumeState(
                    volumeId: deletingID, present: true, attachment: .file(path: "/d", format: .qcow2),
                    observedGeneration: 1),
            ]
            try await send(.running, volumes: held)
            #expect(try await Volume.find(attachedID, on: app.db)?.status == .attached)

            for status in [VMStatus.shutdown, .running, .shutdown] {
                try await send(status, volumes: nil)
                #expect(try await VM.find(vmID, on: app.db)?.status == status)
                let kept = try #require(await Volume.find(attachedID, on: app.db))
                #expect(kept.status == .attached)
                #expect(kept.$vm.id == vmID)
                #expect(kept.errorMessage == nil)
                #expect(try await Volume.find(deletingID, on: app.db)?.isTerminating == true)
            }

            // Once the agent can read its volumes again, a missing one means deleted.
            try await send(.shutdown, volumes: [held[0]])
            #expect(try await Volume.find(attachedID, on: app.db)?.status == .attached)
            #expect(try await Volume.find(deletingID, on: app.db) == nil)
        }
    }

    /// An empty list from an agent that *does* speak volume sync is a real
    /// statement — "I hold no volumes" — and is what confirms the deletion in
    /// `omissionConfirmsDeletion` above. This pins the contrast: same code
    /// path, opposite outcome, decided entirely by nil vs `[]`.
    @Test("An empty volumes list errors a live volume the agent should hold")
    func emptyVolumesListIsAuthoritative() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "empty-list-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId)
            let volumeID = try #require(volume.id)

            _ = try await app.observedStateApplier.apply(report(agentId: agentId, volumes: []))

            let after = try await #require(try await Volume.find(volumeID, on: app.db))
            #expect(after.status == .error)
            #expect(after.errorMessage == "volume data is missing from its agent")
            _ = try await app.observedStateApplier.apply(report(agentId: agentId, volumes: []))
            let stillLost = try #require(await Volume.find(volumeID, on: app.db))
            #expect(stillLost.errorMessage == after.errorMessage)
        }
    }

    /// A volume no agent has ever confirmed is not an error: it may simply be
    /// waiting for its first sync to arrive. Without this, every create would
    /// flash red before it went green.
    @Test("A never-confirmed volume missing from a report is not errored")
    func neverConfirmedVolumeIsNotErrored() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "fresh-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                status: .creating, observedGeneration: 0, storagePath: nil)
            let volumeID = try #require(volume.id)

            _ = try await app.observedStateApplier.apply(report(agentId: agentId, volumes: []))

            let after = try await #require(try await Volume.find(volumeID, on: app.db))
            #expect(after.status == .creating)
        }
    }

    // MARK: - Mutations are accepted, not performed

    @Test("Attaching bumps the generation and records an attach event")
    func attachIsAcceptedAndAttributed() async throws {
        try await withVolumeApp { app, builder, user, project in
            let agentId = try await registerAgent(app: app, named: "mutation-agent")
            let vm = try await builder.createVM(name: "mutation-vm", project: project)
            vm.hypervisorId = agentId
            try await vm.save(on: app.db)
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId, generation: 4)
            let volumeID = try #require(volume.id)
            let vmID = try #require(vm.id)

            let accepted = try await app.resourceMutation.accept(
                .attach, on: volume, actor: .user(try user.requireID()), dispatch: .stateSync,
                on: app.db, app: app
            ) { @Sendable _ in
                volume.$vm.id = vmID
                volume.deviceName = "disk1"
            }

            #expect(accepted.targetGeneration == 5)

            let stored = try await #require(try await Volume.find(volumeID, on: app.db))
            #expect(stored.generation == 5)
            #expect(stored.$vm.id == vmID)
            // Not converged: the agent has not seen generation 5 yet, which is
            // exactly what a client watching `conditions` should observe.
            #expect(stored.conditions.converged == false)
            #expect(stored.conditions.targetGeneration == 5)
            // A live deadline is what says a mutation is outstanding.
            #expect(stored.convergenceDeadline != nil)

            let event = try await #require(
                try await ResourceEvent.latest(
                    .requested, resourceKind: .volume, resourceID: volumeID, on: app.db))
            #expect(event.mutation == .attach)
            #expect(event.targetGeneration == 5)
        }
    }

    @Test("A delete stamps the finalizer before marking the volume absent")
    func deleteStampsThenMarks() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "delete-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId, generation: 2)
            let volumeID = try #require(volume.id)

            _ = try await app.resourceMutation.accept(
                .delete, on: volume, actor: .user(try user.requireID()), dispatch: .stateSync,
                on: app.db, app: app
            ) { @Sendable db in
                try await ResourceFinalizerService.stampForDeletion(volume, on: db)
                volume.setDesiredStatus(.absent)
            }

            let stored = try await #require(try await Volume.find(volumeID, on: app.db))
            #expect(stored.desiredStatus == .absent)
            #expect(stored.finalizers == [ResourceFinalizer.agentAbsent.rawValue])
            // The row survives the request: only the agent's confirmation of
            // absence removes it.
            #expect(stored.isTerminating)
        }
    }

    @Test("Reaping a boot volume clears its parent VM finalizer")
    func bootVolumeReapAcknowledgesParent() async throws {
        try await withVolumeApp { app, builder, user, project in
            let vm = try await builder.createVM(name: "boot-owner", project: project)
            let vmID = try vm.requireID()
            vm.setDesiredStatus(.absent)
            vm.finalizers = [
                ResourceFinalizer.agentAbsent.rawValue,
                ResourceFinalizer.bootVolumeAbsent.rawValue,
            ]
            try await vm.save(on: app.db)

            let boot = Volume(
                name: "boot", description: "", projectID: try project.requireID(),
                environment: vm.environment, size: vm.disk, volumeType: .boot,
                createdByID: try user.requireID())
            boot.$vm.id = vmID
            boot.deviceName = "disk0"
            boot.bootOrder = 0
            boot.setDesiredStatus(.absent)
            try await boot.save(on: app.db)

            #expect(try await Volume.reap(boot, on: app.db, app: app))
            #expect(try await Volume.find(try boot.requireID(), on: app.db) == nil)

            let parent = try #require(try await VM.find(vmID, on: app.db))
            #expect(parent.finalizers == [ResourceFinalizer.agentAbsent.rawValue])
        }
    }

    /// Reaping a volume must revoke its snapshots' bindings *before* the FK
    /// cascade takes those rows away — the same read-before-delete ordering the
    /// VM and sandbox reaps have.
    @Test("Reaping a volume revokes its snapshot bindings before the cascade")
    func reapRevokesSnapshotBindings() async throws {
        try await withVolumeApp { app, _, user, project in
            let agentId = try await registerAgent(app: app, named: "binding-agent")
            let volume = try await makeVolume(
                on: app, user: user, project: project, agentId: agentId,
                desired: .absent, generation: 2)
            let volumeID = try #require(volume.id)

            let snapshot = VolumeSnapshot(
                name: "snap", description: "", volumeID: volumeID,
                projectID: try project.requireID(), environment: "development", size: 1 << 30,
                createdByID: try user.requireID())
            try await snapshot.save(on: app.db)
            let snapshotID = try #require(snapshot.id)
            try await RoleBindingService.grant(
                principalType: .user, principalID: try user.requireID(), role: .admin,
                nodeType: .volumeSnapshot, nodeID: snapshotID, createdBy: user.id, on: app.db)

            #expect(try await Volume.reap(volume, on: app.db, app: app))
            #expect(try await Volume.find(volumeID, on: app.db) == nil)

            let remaining = try await RoleBinding.query(on: app.db)
                .filter(\.$nodeType == IAMNodeType.volumeSnapshot.rawValue)
                .filter(\.$nodeID == snapshotID)
                .count()
            #expect(remaining == 0)
        }
    }
}
