import Foundation
import Fluent
import NIOConcurrencyHelpers
import NIOCore
import SQLKit
import StratoAPITypes
import StratoShared
import Vapor

actor WorkloadPlacementService {
    private let app: Application

    init(app: Application) {
        self.app = app
    }

    private struct PlacementInputsChanged: Error {}

    // MARK: - VM Operations

    /// Selects an agent, persists the VM placement, and triggers desired-state sync.
    func createVM(
        vm: VM,
        db: Database,
        strategy: SchedulingStrategy? = nil,
        image: Image? = nil,
        attemptDeadline: Date? = nil
    ) async throws {
        let imageBaseImporter = NIOLockedValueBox<String?>(nil)
        let started = ContinuousClock.now
        var outcome = "failed"
        defer { Telemetry.recordHostPlacement(workload: "vm", outcome: outcome, duration: .now - started) }
        let agentID = try await AdvisoryLock.withSessionLock(
            .object(.vmPlacement, id: vm.requireID()), on: db,
            timeout: .seconds(30), pollInterval: .milliseconds(25), logger: app.logger,
            preserveCompletedValueOnReleaseFailure: true
        ) { [self] connection in
            let database = try PinnedTransactionConnection(connection)
            return try await placeVM(
                vm: vm, db: database, strategy: strategy, image: image,
                attemptDeadline: attemptDeadline, attemptsRemaining: 3,
                imageBaseImporter: imageBaseImporter)
        }
        outcome = agentID == nil ? "skipped" : "placed"
        // Doorbell delivery queries app.db. Release the pinned placement lease
        // first, including on deployments with one connection per event loop.
        if let importer = imageBaseImporter.withLockedValue({ $0 }), importer != agentID {
            await app.agentService.ringDesiredStateDoorbell(agentId: importer)
        }
        if let agentID { await app.agentService.syncDesiredState(agentId: agentID) }
    }

    private func placeVM(
        vm: VM, db: Database, strategy: SchedulingStrategy?, image: Image?,
        attemptDeadline: Date?, attemptsRemaining: Int,
        imageBaseImporter: NIOLockedValueBox<String?>
    ) async throws -> String? {
        let vmId = try vm.requireID().uuidString
        let imageArchitecture = image?.architecture
        var reservedAgentId: String?

        // Plan and reserve without holding a database transaction. Revalidate
        // the captured inputs under the VM lock before persisting placement.
        let agentId: String
        do {
            let tx = db
            guard let plannedVM = try await VM.find(vm.id, on: db) else {
                throw Abort(.notFound, reason: "VM no longer exists")
            }
            // Placement realizes the current resource, including metadata or
            // sizing edits accepted while this work was queued. Deletion is
            // the intent that cancels it; the transaction rechecks it below.
            if plannedVM.desiredStatus == .absent { return nil }
            if let attemptDeadline {
                guard plannedVM.convergenceDeadline == attemptDeadline,
                    attemptDeadline > (try await ClusterClock.read(on: db)).date
                else { throw Abort(.conflict, reason: "Placement retry expired or was superseded") }
            }
            if let placedAgent = plannedVM.hypervisorId {
                vm.hypervisorId = placedAgent
                return nil
            }
            if let snapshot = plannedVM.resourceClass {
                plannedVM.resourceClass = try await WorkloadResourceClassService.currentPolicy(snapshot, on: db)
            }
            let currentVM = plannedVM
            let currentVMID = try currentVM.requireID()
            let bootVolumes = try await Volume.query(on: tx)
                .filter(\.$vm.$id == currentVMID)
                .filter(\.$volumeType == .boot)
                .filter(\.$desiredStatus == .present)
                .with(\.$pool)
                .all()
            guard bootVolumes.count == 1, let bootVolume = bootVolumes.first else {
                throw Abort(
                    .internalServerError,
                    reason: "VM \(vmId) must have exactly one managed boot volume before placement")
            }
            guard let bootPool = bootVolume.pool else {
                throw Abort(.internalServerError, reason: "VM \(vmId)'s boot volume has no storage pool")
            }

            // A network pinned to a site exists only in that site's OVN
            // deployment, so it pins the VM's placement (issue #343).
            let requiredSiteID = try await pinnedSiteID(for: currentVM, on: tx)
            if bootPool.mode == .ceph, let requiredSiteID,
                requiredSiteID != bootPool.$site.id
            {
                throw Abort(
                    .conflict,
                    reason:
                        "VM \(vmId)'s network and Ceph boot pool belong to different sites")
            }
            let importer = await CephImageBaseService(app: app).prepare(
                imageID: bootVolume.$sourceImage.id,
                kind: currentVM.hypervisorType == .firecracker ? .rootfs : .diskImage, pool: bootPool, on: tx)
            if let importer { imageBaseImporter.withLockedValue { $0 = importer } }

            // Host DHCP serves Apple VMs, not the logical network.
            let networkIDs =
                currentVM.hypervisorType == .appleVirtualization
                ? []
                : try await VMNetworkInterface.query(on: tx)
                    .filter(\.$vm.$id == currentVMID).all().map(\.logicalNetworkID)

            // Reserve from an unlocked snapshot; every requirement is checked
            // again under the row lock before this becomes desired state.
            let plannedRequirements = SchedulerService.placementRequirements(
                for: currentVM, architecture: imageArchitecture, siteID: requiredSiteID,
                diskBytes: bootPool.mode == .ceph ? 0 : nil)
            let selectedAgent: SchedulableAgent
            do {
                selectedAgent = try await reserveHost(
                    for: HostRequest(
                        projectID: currentVM.$project.id, requirements: plannedRequirements, workloadID: vmId,
                        name: currentVM.name, strategy: strategy, pool: bootPool, networkIDs: networkIDs),
                    on: tx)
            } catch let error as SchedulerError {
                app.logger.error("Scheduler failed to find suitable agent: \(error)")
                // Preserve the scheduler's reason (unsupported hypervisor,
                // arch mismatch, insufficient resources, ...) instead of
                // collapsing every placement failure into a generic one.
                throw AgentServiceError.schedulingFailed(error.description)
            }
            let selectedAgentId = selectedAgent.id
            reservedAgentId = selectedAgentId

            let plannedGeneration = plannedVM.generation
            let plannedVolumeGeneration = bootVolume.generation
            let plannedPoolMode = bootPool.mode
            let plannedPoolMembers = bootPool.memberAgentIds
            let plannedPoolSite = bootPool.$site.id
            agentId = try await db.transaction { [self] tx in
                guard try await vm.lockAndRefresh(on: tx),
                    let currentVM = try await VM.find(vm.id, on: tx),
                    let currentBootVolume = try await Volume.find(bootVolume.id, on: tx),
                    let currentBootPool = try await currentBootVolume.$pool.get(on: tx)
                else { throw Abort(.notFound, reason: "VM placement inputs no longer exist") }
                guard currentVM.desiredStatus != .absent else {
                    throw Abort(.conflict, reason: "VM was deleted during placement")
                }
                // A timeout can leave generation unchanged for a shutdown VM.
                // Fence this exact retry under the row lock, including expiry
                // before the sweep has recorded its terminal verdict.
                if let attemptDeadline {
                    guard currentVM.convergenceDeadline == attemptDeadline,
                        attemptDeadline > (try await ClusterClock.read(on: tx)).date
                    else { throw Abort(.conflict, reason: "Placement retry expired or was superseded") }
                }
                if currentVM.hypervisorId != nil { throw PlacementInputsChanged() }
                if let snapshot = currentVM.resourceClass {
                    currentVM.resourceClass = try await WorkloadResourceClassService.currentPolicy(snapshot, on: tx)
                }
                if currentBootPool.mode == .ceph {
                    guard let selectedUUID = UUID(uuidString: selectedAgentId) else { throw PlacementInputsChanged() }
                    guard let selectedRow = try await Agent.find(selectedUUID, on: tx),
                        StoragePool.agentCanReach(
                            agent: selectedRow, pool: currentBootPool, replicaAgentIds: [],
                            at: try await ClusterClock.read(on: tx))
                    else { throw PlacementInputsChanged() }
                }
                let currentRequirements = SchedulerService.placementRequirements(
                    for: currentVM, architecture: imageArchitecture, siteID: requiredSiteID,
                    diskBytes: currentBootPool.mode == .ceph ? 0 : nil)
                guard currentRequirements == plannedRequirements,
                    currentVM.$sourceImage.id == plannedVM.$sourceImage.id,
                    currentVM.generation == plannedGeneration,
                    currentBootVolume.generation == plannedVolumeGeneration,
                    currentBootVolume.$vm.id == currentVM.id,
                    currentBootVolume.$pool.id == bootVolume.$pool.id,
                    currentBootVolume.desiredStatus == .present,
                    currentBootVolume.volumeType == .boot,
                    currentBootPool.mode == plannedPoolMode,
                    currentBootPool.memberAgentIds == plannedPoolMembers,
                    currentBootPool.$site.id == plannedPoolSite,
                    try await pinnedSiteID(for: currentVM, on: tx) == requiredSiteID
                else {
                    throw PlacementInputsChanged()
                }
                let bootVolume = currentBootVolume
                guard try await Agent.acceptsNewWork(selectedAgentId, on: tx) else {
                    if attemptsRemaining > 1 { throw PlacementInputsChanged() }
                    throw Agent.stoppedTakingNewWork
                }
                try await self.requireNetworkAuthority(
                    forAgentId: selectedAgentId, workloadId: vmId,
                    consequence: "the VM's network would never be realized and it would never boot", on: tx)

                // Persist only from the current row. From here the VM is part
                // of the agent's desired state and every sync path carries it.
                try await WorkloadResourceClassService.requireHostReadiness(
                    currentVM.resourceClass,
                    backend: currentVM.hypervisorType.resourceClassBackend, agentID: selectedAgentId, on: tx)
                let requirements = SchedulerService.placementRequirements(
                    for: currentVM, architecture: imageArchitecture, siteID: requiredSiteID)
                if let admission = try await WorkloadResourceClassService.placement(
                    currentVM.resourceClass,
                    cpus: currentVM.cpu, memory: requirements.memoryReservation(on: selectedAgent), on: tx)
                {
                    currentVM.resourceClass = admission.snapshot
                    currentVM.admittedReservation = admission.reservation
                }
                let charge = PlacementCommitment(
                    kind: .vm, workloadID: currentVMID, generation: currentVM.generation,
                    bootVolumeID: currentRequirements.disk > 0 ? bootVolume.id : nil,
                    amount: .init(
                        memory: currentRequirements.effectiveMemory(on: selectedAgent),
                        disk: currentRequirements.disk, cpuMicroUnits: currentRequirements.effectiveCPU))
                guard
                    try await ResourceAdmissionService.stagePlacement(
                        charge, agentID: UUID(protocolString: selectedAgentId), on: tx)
                else {
                    if attemptsRemaining > 1 { throw PlacementInputsChanged() }
                    throw AgentServiceError.schedulingFailed("Host capacity changed during placement")
                }
                currentVM.hypervisorId = selectedAgentId
                try await currentVM.save(on: tx)

                let bootVolumeID = try bootVolume.requireID()
                let existingReplicas = try await VolumeReplica.query(on: tx)
                    .filter(\.$volume.$id == bootVolumeID)
                    .all()
                guard existingReplicas.isEmpty else {
                    throw Abort(
                        .conflict,
                        reason: "Boot volume \(bootVolumeID) was already placed before VM \(vmId)")
                }
                bootVolume.attachedAgentId = selectedAgentId
                switch bootPool.mode {
                case .local:
                    try await bootVolume.save(on: tx)
                    try await VolumeReplica(
                        volumeID: bootVolumeID,
                        agentId: selectedAgentId,
                        state: .provisioning,
                        generation: bootVolume.generation
                    ).save(on: tx)
                case .ceph:
                    bootVolume.reconcilerAgentId = selectedAgentId
                    try await bootVolume.save(on: tx)
                }
                if let attemptDeadline {
                    guard attemptDeadline > (try await ClusterClock.read(on: tx)).date else {
                        throw Abort(.conflict, reason: "Placement retry expired before commit")
                    }
                }
                return selectedAgentId
            }
        } catch {
            // The placement never became desired state, so nothing will ever
            // account for the reservation — release it rather than pinning
            // capacity until the TTL.
            if let reservedAgentId {
                await app.coordination.releaseReservation(agentId: reservedAgentId, vmId: vmId)
            }
            if error is PlacementInputsChanged, attemptsRemaining > 1 {
                Telemetry.recordPlacementRetry(reason: "inputs_changed")
                // Retry only optimistic input validation, never a transaction
                // abort or an ambiguous commit; generic DB retries are separate.
                return try await placeVM(
                    vm: vm, db: db, strategy: strategy, image: image,
                    attemptDeadline: attemptDeadline, attemptsRemaining: attemptsRemaining - 1,
                    imageBaseImporter: imageBaseImporter)
            }
            throw error
        }

        // The assignment and its full charge are durable before dropping
        // the short-lived selection key. A crash leaves only a TTL overlap.
        await app.coordination.releaseReservation(agentId: agentId, vmId: vmId)

        // Keep the caller's instance coherent for call sites that inspect it
        // after this method; persistence above deliberately used the reload.
        vm.hypervisorId = agentId

        app.logger.info(
            "VM creation dispatched via desired-state doorbell",
            metadata: [
                "strato.vm.id": .string(vmId),
                "strato.agent.id": .string(agentId),
            ])

        return agentId
    }

    /// Places a sandbox on a compatible Firecracker agent. Networked sandboxes
    /// additionally require overlay support, sandbox networking, and the NIC's site.
    func createSandbox(sandbox: Sandbox, db: Database) async throws {
        let started = ContinuousClock.now
        var outcome = "failed"
        defer { Telemetry.recordHostPlacement(workload: "sandbox", outcome: outcome, duration: .now - started) }
        let agentId = try await placeSandbox(sandbox, db: db, attemptsRemaining: 3)
        outcome = agentId == nil ? "skipped" : "placed"
    }

    private func placeSandbox(_ sandbox: Sandbox, db: Database, attemptsRemaining: Int) async throws -> String? {
        let sandboxId = sandbox.id?.uuidString ?? ""

        // The NIC rows are written in the create transaction, before placement
        // runs, so they are authoritative here — the same guarantee the VM
        // path's `pinnedSiteID` relies on.
        let nic = try await sandbox.$networkInterfaces.get(on: db)
        let sandboxSiteID = try await pinnedSiteID(forNetworkIDs: nic.map(\.logicalNetworkID), on: db)

        var requiredArchitecture: CPUArchitecture?
        // The hosts that can restore the snapshot. Nil without one.
        var restoreHosts: [SchedulableAgent]?
        if let snapshotID = sandbox.restoredFromSnapshotId {
            guard let snapshot = try await SandboxSnapshot.find(snapshotID, on: db),
                snapshot.isReady
            else {
                throw AgentServiceError.schedulingFailed(
                    "the restore snapshot is unavailable or not ready")
            }
            guard
                snapshot.guestControlProtocolVersion.map(SandboxGuestControlProtocol.supports) == true
            else {
                throw AgentServiceError.schedulingFailed(
                    "snapshot uses unsupported guest control protocol "
                        + "\(snapshot.guestControlProtocolVersion.map(String.init) ?? "missing"); "
                        + "version \(SandboxGuestControlProtocol.currentVersion) is required, so delete "
                        + "and recapture it after upgrading the sandbox guest image"
                )
            }

            let schedulableAgents = await schedulableAgentsFromDatabase(serving: sandbox.$project.id)
            // Candidates (issue #428): the snapshot's own agent restores from
            // local artifacts; once exported, any agent that satisfies the
            // recorded architecture, Firecracker, and CPU compatibility
            // constraints can stage the archive from object storage instead.
            //
            // A *networked* fork adds one more, and it applies to the pinned
            // agent too (STR-104): remapping the checkpointed network device
            // needs Firecracker 1.12+, which the capture path does not, so a
            // snapshot's own host can be unable to fork it. Filtering here is
            // what turns that into a scheduling failure naming the version
            // rather than a placement onto a host that refuses permanently.
            let forkNeedsNetworkRemap = !nic.isEmpty
            var candidates: [SchedulableAgent] = []
            var networkRemapBlocker: String?
            if let pinnedAgentID = snapshot.agentId,
                let pinned = schedulableAgents.first(where: { $0.id == pinnedAgentID })
            {
                var pinnedBlocker: String?
                if forkNeedsNetworkRemap, let pinnedUUID = UUID(uuidString: pinnedAgentID),
                    let pinnedRow = try await Agent.find(pinnedUUID, on: db)
                {
                    pinnedBlocker = SandboxSnapshotCompatibility.networkedForkBlocker(
                        snapshot: snapshot, target: pinnedRow)
                }
                if let pinnedBlocker {
                    networkRemapBlocker = pinnedBlocker
                } else {
                    candidates.append(pinned)
                }
            }
            if snapshot.isExported {
                let otherIDs =
                    schedulableAgents
                    .filter { $0.id != snapshot.agentId }
                    .compactMap { UUID(uuidString: $0.id) }
                if !otherIDs.isEmpty {
                    // The compatibility inputs (probed Firecracker version,
                    // host CPU model) live on the agent rows, not in
                    // SchedulableAgent — fetch them for the survivors only.
                    let rows = try await Agent.query(on: db).filter(\.$id ~~ otherIDs).all()
                    let compatibleIDs = Set(
                        rows.filter {
                            SandboxSnapshotCompatibility.restoreBlocker(snapshot: snapshot, target: $0) == nil
                                && (!forkNeedsNetworkRemap
                                    || SandboxSnapshotCompatibility.networkedForkBlocker(
                                        snapshot: snapshot, target: $0) == nil)
                        }.compactMap { $0.id?.uuidString })
                    candidates += schedulableAgents.filter { compatibleIDs.contains($0.id) }
                }
            }
            guard !candidates.isEmpty else {
                if let networkRemapBlocker, !snapshot.isExported {
                    throw AgentServiceError.schedulingFailed(networkRemapBlocker)
                }
                if snapshot.isExported {
                    throw AgentServiceError.schedulingFailed(
                        "no schedulable agent is compatible with the restore snapshot (need Firecracker \(SandboxSnapshotCompatibility.normalizedFirecrackerVersion(snapshot.firecrackerVersion) ?? "unknown") on \(snapshot.architecture ?? "unknown")\(forkNeedsNetworkRemap ? " — at least \(FirecrackerSnapshotFeatures.networkOverridesMinimumVersion) to remap the NIC" : ""), and a matching CPU template or identical CPU)"
                    )
                }
                throw AgentServiceError.schedulingFailed(
                    "snapshot artifacts are pinned to agent \(snapshot.agentId ?? "unknown"), which is not schedulable; export the snapshot to allow cross-agent placement"
                )
            }
            restoreHosts = try await excludingHostsWithoutIPv6OnlyNetworks(
                candidates, networkIDs: nic.map(\.logicalNetworkID), on: db)
            if let rawArchitecture = snapshot.architecture {
                guard let architecture = CPUArchitecture(rawValue: rawArchitecture) else {
                    throw AgentServiceError.schedulingFailed(
                        "restore snapshot records unsupported architecture '\(rawArchitecture)'")
                }
                requiredArchitecture = architecture
            }
        }

        let placementCandidates = restoreHosts
        let placementArchitecture = requiredArchitecture
        let reservedAgent = NIOLockedValueBox<String?>(nil)
        let requestedDisk = sandbox.disk
        let agentId: String?
        do {
            agentId = try await db.transaction { tx -> String? in
                guard try await sandbox.lockAndRefresh(on: tx), sandbox.desiredStatus != .absent else { return nil }
                if let placedAgent = sandbox.hypervisorId { return placedAgent }
                guard sandbox.suspensionEvidence == nil else {
                    throw Abort(.conflict, reason: "Local suspension checkpoint is pinned to its owning agent")
                }
                let scheduledClass: WorkloadResourceClassSnapshot?
                if let snapshot = sandbox.resourceClass {
                    scheduledClass = try await WorkloadResourceClassService.currentPolicy(snapshot, on: tx)
                } else {
                    scheduledClass = nil
                }
                let host = try await self.reserveHost(
                    for: HostRequest(
                        projectID: sandbox.$project.id,
                        requirements: VMPlacementRequirements(
                            cpu: sandbox.cpus, memory: sandbox.memory, disk: 0,
                            hypervisorType: .firecracker, architecture: placementArchitecture,
                            requiresInterVMNetworking: !nic.isEmpty, siteID: sandboxSiteID,
                            requiresSandboxRuntime: true, requiresSandboxNetworking: !nic.isEmpty,
                            // For a fork too: an older host would download the whole
                            // disk, empty parts included.
                            requiresSandboxDiskSize: sandbox.disk != nil,
                            resourceClass: scheduledClass),
                        workloadID: sandboxId, name: sandbox.name,
                        networkIDs: nic.map(\.logicalNetworkID)),
                    among: placementCandidates, on: tx)
                let selected = host.id
                reservedAgent.withLockedValue { $0 = selected }
                guard try await Agent.acceptsNewWork(selected, on: tx) else { throw Agent.stoppedTakingNewWork }
                try await self.requireNetworkAuthority(
                    forAgentId: selected, workloadId: sandboxId,
                    consequence: "the sandbox's network would never be realized and it would never start", on: tx)
                try await WorkloadResourceClassService.requireHostReadiness(
                    scheduledClass, backend: .jailedFirecrackerSandbox, agentID: selected, on: tx)
                if let admission = try await WorkloadResourceClassService.placement(
                    scheduledClass,
                    cpus: sandbox.cpus, memory: .sandbox(memoryBytes: sandbox.memory), on: tx)
                {
                    sandbox.resourceClass = admission.snapshot
                    sandbox.admittedReservation = admission.reservation
                }
                // Only now is it known whether the host can apply the default.
                if sandbox.disk == nil, sandbox.restoredFromSnapshotId == nil,
                    host.supportsSandboxDiskSize
                {
                    sandbox.disk = SandboxCreationWorkflow.defaultDiskBytes
                }
                let policy = scheduledClass?.policy ?? .guaranteed
                let charge = PlacementCommitment(
                    kind: .sandbox, workloadID: try sandbox.requireID(), generation: sandbox.generation,
                    amount: .init(
                        memory: policy.memoryReservation(.sandbox(memoryBytes: sandbox.memory)).effectiveBytes,
                        disk: 0, cpuMicroUnits: policy.cpuMicroUnits(cpus: sandbox.cpus)))
                guard
                    try await ResourceAdmissionService.stagePlacement(
                        charge, agentID: UUID(protocolString: selected), on: tx)
                else { throw PlacementInputsChanged() }
                sandbox.hypervisorId = selected
                try await sandbox.save(on: tx)
                return selected
            }
        } catch {
            if let selected = reservedAgent.withLockedValue({ $0 }) {
                await app.coordination.releaseReservation(agentId: selected, vmId: sandboxId)
            }
            if error is PlacementInputsChanged {
                guard attemptsRemaining > 1 else {
                    throw AgentServiceError.schedulingFailed("Host capacity changed during placement")
                }
                Telemetry.recordPlacementRetry(reason: "inputs_changed")
                // The rolled back attempt may have set the default, which only
                // some hosts can apply. `lockAndRefresh` doesn't reload it.
                sandbox.disk = requestedDisk
                return try await placeSandbox(sandbox, db: db, attemptsRemaining: attemptsRemaining - 1)
            }
            if let scheduling = error as? SchedulerError {
                throw AgentServiceError.schedulingFailed(scheduling.description)
            }
            throw error
        }
        if let selected = reservedAgent.withLockedValue({ $0 }) {
            await app.coordination.releaseReservation(agentId: selected, vmId: sandboxId)
        }
        guard let agentId else { return nil }
        app.logger.info(
            "Sandbox creation dispatched via desired-state doorbell",
            metadata: [
                "strato.sandbox.id": .string(sandboxId), "strato.agent.id": .string(agentId),
            ])
        await app.agentService.syncDesiredState(agentId: agentId)
        return agentId
    }

    /// Refuses overlay placement when the selected site's controller cannot author topology.
    private func requireNetworkAuthority(
        forAgentId agentId: String, workloadId: String, consequence: String, on db: Database
    ) async throws {
        guard let agentUUID = UUID(uuidString: agentId),
            let agent = try await Agent.find(agentUUID, on: db)
        else { return }
        let instant = try await ClusterClock.read(on: db)
        guard agent.supportsInterVMNetworking(at: instant) else { return }
        let authority = try await SiteNetworkAuthority.resolve(
            forAgent: agent,
            offlineGrace: app.controlPlaneConfiguration.double(.siteControllerOfflineGraceSeconds),
            on: db)
        guard
            let reason = SiteNetworkAuthority.refusalReason(
                authority, host: agent, consequence: consequence)
        else { return }
        // The caller releases after the transaction has rolled back.
        throw AgentServiceError.schedulingFailed(reason)
    }

    /// Returns the site required by the VM's attached networks.
    private func pinnedSiteID(for vm: VM, on db: Database) async throws -> UUID? {
        guard let vmID = vm.id else { return nil }
        let nics = try await VMNetworkInterface.query(on: db)
            .filter(\.$vm.$id == vmID)
            .all()
        return try await pinnedSiteID(forNetworkIDs: nics.map(\.logicalNetworkID), on: db)
    }

    /// Rejects workloads whose networks belong to different sites.
    private func pinnedSiteID(forNetworkIDs ids: [UUID], on db: Database) async throws -> UUID? {
        let networkIDs = Set(ids)
        guard !networkIDs.isEmpty else { return nil }

        let networks = try await LogicalNetwork.query(on: db)
            .filter(\.$id ~~ Array(networkIDs))
            .all()
        let siteIDs = Set(networks.compactMap { $0.$site.id })
        guard siteIDs.count <= 1 else {
            throw AgentServiceError.schedulingFailed(
                "workload attaches networks pinned to different sites; no host can satisfy both")
        }
        return siteIDs.first
    }

    // MARK: - Agent Selection

    /// What a host is wanted for.
    private struct HostRequest: Sendable {
        let projectID: UUID
        let requirements: VMPlacementRequirements
        let workloadID: String
        let name: String
        var strategy: SchedulingStrategy?
        /// Where the workload's boot disk goes, if it has one.
        var pool: StoragePool?
        let networkIDs: [UUID]
    }

    /// How many hosts a placement reads first. Each further step reads twice as
    /// many. Enough for a burst of creates, whose reservations push the first
    /// hosts down the list.
    private static let firstHosts = 32

    /// Selects a host and reserves the workload's resources on it.
    ///
    /// Reads the hosts that the strategy prefers first, and stops as soon as no
    /// unread host could be a better choice. When none would do, or the strategy
    /// has to see every host, all of the project's hosts are read. That also
    /// gives the reason of a failure, which depends on all of them.
    private func reserveHost(
        for request: HostRequest, among candidates: [SchedulableAgent]? = nil, on db: any Database
    ) async throws -> SchedulableAgent {
        func reserve(from hosts: [SchedulableAgent]) async throws -> SchedulableAgent {
            try await app.scheduler.selectAndReserveAgent(
                requirements: request.requirements, vmId: request.workloadID, from: hosts,
                coordination: app.coordination, strategy: request.strategy, vmName: request.name)
        }
        if let candidates { return try await reserve(from: candidates) }

        if let order = HostRanking.Order(try request.strategy ?? app.scheduler.defaultStrategy) {
            let poolMembers = request.pool?.mode == .local ? request.pool?.memberAgentIds ?? [] : []
            let ranking = HostRanking(
                order: order, requirements: request.requirements,
                scopes: try await OrganizationScope.containing(projectID: request.projectID, on: db),
                storageHosts: poolMembers.isEmpty ? nil : poolMembers.compactMap { UUID(uuidString: $0) })
            var read = try await IPv6OnlyNetworkSupport.unusableHosts(forNetworkIDs: request.networkIDs, on: db)
                .map(\.id)
            var hosts: [SchedulableAgent] = []
            var count = Self.firstHosts
            while true {
                let started = ContinuousClock.now
                let next = try await ranking.next(count, after: read, on: db)
                guard let last = next.last else { break }
                read += next.map(\.id)
                let rows = try await Agent.query(on: db)
                    .filter(\.$id ~~ next.map(\.id))
                    .filter(\.$status == .online)
                    .filter(\.$cordoned == false)
                    .all()
                hosts += try await reaching(request.pool, among: schedulable(rows, on: db), on: db)
                Telemetry.recordPlacementHostsRead(rows.count, search: "short_list", duration: .now - started)
                let isLast = next.count < count
                let leastUnread = isLast || order == .random ? .infinity : last.utilization
                // Hosts read before count again, as their reservations may have changed.
                let host = try await app.scheduler.reserveAgent(
                    requirements: request.requirements, vmId: request.workloadID, from: hosts,
                    unread: .init(leastUtilization: leastUnread), coordination: app.coordination,
                    strategy: request.strategy, vmName: request.name)
                if let host { return host }
                if isLast { break }
                count *= 2
            }
        }

        let all = try await excludingHostsWithoutIPv6OnlyNetworks(
            reaching(request.pool, among: schedulableAgentsFromDatabase(serving: request.projectID, on: db), on: db),
            networkIDs: request.networkIDs, on: db)
        return try await reserve(from: all)
    }

    /// The hosts that can use a storage pool.
    private func reaching(
        _ pool: StoragePool?, among agents: [SchedulableAgent], on db: any Database
    ) async throws -> [SchedulableAgent] {
        guard let pool, !agents.isEmpty else { return agents }
        switch pool.mode {
        case .local:
            // Historical local behavior: an empty membership list
            // means every otherwise-schedulable agent.
            let members = pool.memberAgentIds
            return agents.filter { members.isEmpty || members.contains($0.id) }
        case .ceph:
            let instant = try await ClusterClock.read(on: db)
            let rows = try await Agent.query(on: db)
                .filter(\.$id ~~ agents.compactMap { UUID(uuidString: $0.id) })
                .all()
            let reachable = Set(
                rows.filter { StoragePool.agentCanReach(agent: $0, pool: pool, replicaAgentIds: [], at: instant) }
                    .compactMap { $0.id?.uuidString })
            return agents.filter { reachable.contains($0.id) }
        }
    }

    /// Leaves out hosts too old for the workload's networks without IPv4, and
    /// says so when nothing else is left.
    private func excludingHostsWithoutIPv6OnlyNetworks(
        _ agents: [SchedulableAgent], networkIDs: [UUID], on db: Database
    ) async throws -> [SchedulableAgent] {
        let unusable = try await IPv6OnlyNetworkSupport.unusableHosts(forNetworkIDs: networkIDs, on: db)
        let excluded = Set(unusable.map(\.id.uuidString))
        let usable = agents.filter { !excluded.contains($0.id) }
        guard usable.isEmpty, !agents.isEmpty else { return usable }
        throw AgentServiceError.schedulingFailed(
            IPv6OnlyNetworkSupport.reason(
                agents.filter { excluded.contains($0.id) }.map(\.name), consequence: "Update the agent"))
    }

    /// The scheduler's view of every host that serves the project and takes new
    /// work, for the callers that need all of them.
    func schedulableAgentsFromDatabase(
        serving projectID: UUID, on database: (any Database)? = nil
    ) async -> [SchedulableAgent] {
        let db = database ?? app.db
        do {
            let started = ContinuousClock.now
            let scopes = try await OrganizationScope.containing(projectID: projectID, on: db)
            let online = try await Agent.query(on: db)
                .filter(\.$status == .online)
                .filter(\.$cordoned == false)
                .owned(by: scopes)
                .all()
            let agents = try await schedulable(online, on: db)
            Telemetry.recordPlacementHostsRead(online.count, search: "all_hosts", duration: .now - started)
            return agents
        } catch {
            app.logger.error("Failed to load schedulable agents from database: \(error)")
            return []
        }
    }

    /// The scheduler's view of these agent rows, whose resources heartbeats
    /// refresh through any replica. Leaves out the ones whose presence key is
    /// gone.
    private func schedulable(_ agents: [Agent], on db: any Database) async throws -> [SchedulableAgent] {
        guard !agents.isEmpty else { return [] }
        let ids = agents.compactMap(\.id)
        let identityAgentIDs = try await Self.vmGuestIdentityAgents(among: ids, on: db)
        let diskSizeAgentIDs = try await Self.agents(
            ids, offering: AgentProtocolCompatibility.sandboxDiskSize, on: db)
        // Read after the rows, so telemetry they carry is never in its future.
        let instant = try await ClusterClock.read(on: db)

        // Fail open on nil (store unavailable): the rows said online, and
        // refusing all placement would couple VM creation to Valkey harder
        // than issue #258's degradation policy allows.
        let presence = await app.coordination.agentPresence(
            agentKeys: agents.map(\.identity.key))
        let present =
            presence.map { states in
                zip(agents, states).compactMap { agent, isPresent in
                    isPresent ? agent : nil
                }
            } ?? agents

        let durable = Dictionary(
            uniqueKeysWithValues: try await AgentResourceAdmission.query(on: db).filter(\.$id ~~ ids).all()
                .compactMap { row in row.id.map { ($0, row.state) } })
        return present.compactMap { agent in
            guard let agentId = agent.id?.uuidString else { return nil }
            let state = agent.id.flatMap { durable[$0] } ?? ResourceAdmissionState()
            let capacity = ResourceAdmissionService.capacity(agent: agent, state: state)
            return SchedulableAgent(
                id: agentId,
                name: agent.name,
                totalCPU: agent.totalCPU,
                availableCPU: Int(capacity.cpuMicroUnits / 1_000_000),
                totalMemory: agent.totalMemory,
                availableMemory: capacity.memory,
                totalDisk: agent.totalDisk,
                availableDisk: capacity.disk,
                physicalFreeDisk: agent.physicalFreeDisk,
                qemuOverheadBytes: agent.memoryAccounting?.qemuOverheadBytes
                    ?? WorkloadMemoryReservation.defaultQEMUOverheadBytes,
                memoryAccounting: agent.memoryAccounting,
                status: agent.status,
                supportedHypervisors: agent.supportedHypervisors(at: instant),
                hypervisors: agent.hypervisors,
                architecture: agent.cpuArchitecture,
                supportsInterVMNetworking: agent.supportsInterVMNetworking(at: instant),
                supportsMetadataService: agent.metadataServiceCapable,
                siteID: agent.$site.id,
                supportsSandboxWorkloads: agent.effectiveSandboxCapable(at: instant),
                supportsSandboxNetworking: agent.effectiveSandboxNetworkingCapable(at: instant),
                supportsVTPM: agent.tpmCapable,
                supportsVsock: agent.supportsVsock,
                supportsVMGuestIdentity: agent.id.map(identityAgentIDs.contains) ?? false,
                supportsSandboxDiskSize: agent.id.map(diskSizeAgentIDs.contains) ?? false,
                burstableEvidence: BurstableHostEvidence(agent: agent, evaluatedAt: instant.date),
                availableCPUMicroUnits: capacity.cpuMicroUnits
            )
        }
    }

    private static func agents(
        _ ids: [UUID], offering capability: String, on db: any Database
    ) async throws -> Set<UUID> {
        let rows = try await db.requireSQL().raw(
            """
            SELECT id FROM agents WHERE id = ANY(\(bind: ids)) AND protocol_capabilities::jsonb
                @> to_jsonb(\(bind: capability)::text)
            """
        ).all(decodingColumn: "id", as: UUID.self)
        return Set(rows)
    }

    /// Which of these agents offer to install the identity daemon in a VM.
    static func vmGuestIdentityAgents(among ids: [UUID], on db: any Database) async throws -> Set<UUID> {
        try await agents(ids, offering: AgentProtocolCompatibility.vmGuestIdentity, on: db)
    }
}
