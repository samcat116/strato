import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Starts and stops live migrations (STR-13, ADR 0015). Everything after the
/// start is driven by what the two agents report.
struct VMMigrationService {
    let app: Application

    // MARK: - Start

    /// Picks a target, reserves room there and records the migration. Both
    /// agents learn about it from desired state.
    ///
    /// - Parameter admit: throws to call the move off, in the transaction that records it.
    func start(
        vmID: UUID, targetAgentID: UUID?, requestedByID: UUID?, on database: any Database,
        admit: @escaping @Sendable (any Database) async throws -> Void = { _ in }
    ) async throws -> VMMigration {
        // One placement attempt per VM at a time, as everywhere else.
        let migration = try await AdvisoryLock.withSessionLock(
            .object(.vmPlacement, id: vmID), on: database,
            timeout: .seconds(30), pollInterval: .milliseconds(25), logger: app.logger,
            preserveCompletedValueOnReleaseFailure: true
        ) { connection in
            try await place(
                vmID: vmID, targetAgentID: targetAgentID, requestedByID: requestedByID,
                on: PinnedTransactionConnection(connection), admit: admit)
        }
        await ringDoorbells(migration)
        return migration
    }

    private func place(
        vmID: UUID, targetAgentID: UUID?, requestedByID: UUID?, on db: any Database,
        admit: @escaping @Sendable (any Database) async throws -> Void
    ) async throws -> VMMigration {
        guard let vm = try await VM.find(vmID, on: db) else { throw Abort(.notFound, reason: "VM not found") }
        let subject = try await Subject.load(vm, on: db)
        let candidates = try await candidates(for: subject, named: targetAgentID, on: db)

        let budget = VMMigration.transferBudget(memoryBytes: vm.memory)
            + Double(subject.localDisk?.size ?? 0) / Double(8 << 20)
        let requirements = Self.requirements(for: subject)
        // The reservation goes by the move rather than the VM, so that the end
        // of one attempt never releases the room of the next.
        let id = UUID()
        let selected: String
        do {
            selected = try await app.scheduler.selectAndReserveAgent(
                requirements: requirements, vmId: id.uuidString, from: candidates,
                coordination: app.coordination, vmName: vm.name,
                // Nothing on the target accounts for the guest until it arrives.
                reservationTTLSeconds: Int(budget + VMMigration.verdictBudget)
            ).id
        } catch let error as SchedulerError {
            throw VMMoveRefusal.noRoom(error)
        }

        do {
            guard let targetID = UUID(uuidString: selected) else { throw SchedulerError.noAvailableAgents }
            return try await db.transaction { tx in
                let lockedVolumes = try await VMMigration.lockVolumes(of: vmID, on: tx)
                guard try await vm.lockAndRefresh(on: tx), let current = try await VM.find(vmID, on: tx) else {
                    throw Abort(.notFound, reason: "VM not found")
                }
                // Asked again of the rows as they are now that nothing can
                // change the VM, its volumes or the members of its site.
                try await Site.lockMembership(subject.source.$site.id, for: .share, on: tx)
                let currentSubject = try await Subject.load(current, on: tx)
                guard current.generation == subject.vm.generation,
                    currentSubject.sourceID == subject.sourceID,
                    currentSubject.localDisk == subject.localDisk,
                    Set(currentSubject.volumes.compactMap(\.id)) == lockedVolumes,
                    Self.requirements(for: currentSubject) == requirements,
                    try await Agent.acceptsNewWork(selected, on: tx),
                    let target = try await Agent.find(targetID, on: tx),
                    try await refusal(of: target, for: currentSubject, on: tx) == nil
                else {
                    throw VMMoveRefusal.changedMeanwhile
                }
                try await admit(tx)
                let now = try await ClusterClock.read(on: tx).date
                let migration = VMMigration(
                    id: id, vmID: vmID, sourceAgentID: subject.sourceID, targetAgentID: targetID,
                    requestedByID: requestedByID, deadline: now.addingTimeInterval(budget))
                if let disk = currentSubject.localDisk {
                    var claim = PlacementCommitment(
                        kind: .volume, workloadID: disk.volumeID, generation: disk.generation,
                        bootVolumeID: disk.volumeID, amount: .init(memory: 0, disk: disk.size))
                    claim.migrationID = id
                    guard try await ResourceAdmissionService.stagePlacement(claim, agentID: targetID, on: tx)
                    else { throw VMMoveRefusal.changedMeanwhile }
                    migration.localDisk = disk
                }
                try await migration.create(on: tx)
                return migration
            }
        } catch {
            await app.coordination.releaseReservation(agentId: selected, vmId: id.uuidString)
            throw error
        }
    }

    // MARK: - Eligibility

    /// Why each of these VMs cannot move to another host right now. Those that
    /// can are left out. Whether there is room for all of them at once is only
    /// known when they move.
    func refusals(for vms: [VM], on db: any Database) async throws -> [UUID: VMMoveRefusal] {
        guard !vms.isEmpty else { return [:] }
        let facts = try await SubjectFacts.load(for: vms, on: db)
        var refusals: [UUID: VMMoveRefusal] = [:]
        var hosts: [UUID: ([SchedulableAgent], TargetFacts)] = [:]
        for vm in vms {
            guard let vmID = vm.id else { continue }
            do {
                let subject = try facts.subject(vm)
                let projectID = vm.$project.id
                if hosts[projectID] == nil {
                    let schedulable = await app.workloadPlacement.schedulableAgentsFromDatabase(
                        serving: projectID, on: db)
                    hosts[projectID] = (
                        schedulable, try await TargetFacts.load(schedulable, serving: projectID, on: db)
                    )
                }
                guard let (schedulable, targets) = hosts[projectID] else { continue }
                _ = try app.scheduler.filterEligibleAgents(
                    Self.candidates(for: subject, among: schedulable, targets), for: Self.requirements(for: subject))
            } catch let refusal as VMMoveRefusal {
                refusals[vmID] = refusal
            } catch let error as SchedulerError {
                refusals[vmID] = .noRoom(error)
            }
        }
        return refusals
    }

    /// A VM that may move, with what decides where to.
    struct Subject: Sendable {
        let vm: VM
        let source: Agent
        let sourceID: UUID
        let volumes: [Volume]
        let localDisk: VMMigration.LocalDisk?
        let hasInterfaces: Bool
        /// The hosts whose agents are too old for a network of the VM.
        let outdatedHosts: Set<UUID>

        static func load(_ vm: VM, on db: any Database) async throws -> Subject {
            try await SubjectFacts.load(for: [vm], on: db).subject(vm)
        }
    }

    /// Everything that decides whether VMs may leave their hosts.
    private struct SubjectFacts {
        let moving: Set<UUID>
        let withCheckpoints: Set<UUID>
        let networks: [UUID: [UUID]]
        let networkLimits: [UUID: IPv6OnlyNetworkSupport.Limit]
        let volumes: [UUID: [Volume]]
        let withPendingSnapshots: Set<UUID>
        let copies: [UUID: [VolumeReplica]]
        let snapshots: Set<UUID>
        let diskSources: Set<UUID>
        let sources: [UUID: Agent]
        let instant: ClusterInstant

        static func load(for vms: [VM], on db: any Database) async throws -> SubjectFacts {
            let vmIDs = vms.compactMap(\.id)
            let sourceIDs = Set(vms.compactMap { $0.hypervisorId.flatMap(UUID.init(uuidString:)) })
            let moving = try await VMMigration.query(on: db).filter(\.$vm.$id ~~ vmIDs)
                .filter(\.$status ~~ VMMigrationStatus.active).all().map(\.$vm.id)
            let checkpoints = try await VMSnapshot.query(on: db).filter(\.$vm.$id ~~ vmIDs).all().map(\.$vm.id)
            let volumes = try await Volume.query(on: db).filter(\.$vm.$id ~~ vmIDs).with(\.$pool).all()
            let volumeIDs = volumes.compactMap(\.id)
            let copies = try await VolumeService.allReplicas(volumeIDs: volumeIDs, on: db)
            let snapshots: [VolumeSnapshot] = volumeIDs.isEmpty
                ? [] : try await VolumeSnapshot.query(on: db).filter(\.$volume.$id ~~ volumeIDs).all()
            let interfaces = try await VMNetworkInterface.query(on: db).filter(\.$vm.$id ~~ vmIDs).all()
            let sources =
                sourceIDs.isEmpty ? [] : try await Agent.query(on: db).filter(\.$id ~~ Array(sourceIDs)).all()
            return SubjectFacts(
                moving: Set(moving), withCheckpoints: Set(checkpoints),
                networks: Dictionary(grouping: interfaces, by: \.$vm.id).mapValues { $0.map(\.logicalNetworkID) },
                networkLimits: try await IPv6OnlyNetworkSupport.limits(
                    ofNetworkIDs: Set(interfaces.map(\.logicalNetworkID)), on: db),
                volumes: Dictionary(grouping: volumes.filter { $0.$vm.id != nil }, by: { $0.$vm.id! }),
                withPendingSnapshots: Set(snapshots.filter { !$0.isConverged }.map(\.$volume.id)),
                copies: copies, snapshots: Set(snapshots.map(\.$volume.id)),
                diskSources: try await VMMigrationService.diskHosts(sourceIDs, on: db),
                sources: Dictionary(
                    sources.compactMap { agent in agent.id.map { ($0, agent) } }, uniquingKeysWith: { one, _ in one }),
                // Read after the rows, so that nothing they carry is in its future.
                instant: try await ClusterClock.read(on: db))
        }

        func subject(_ vm: VM) throws -> Subject {
            let vmID = try vm.requireID()
            guard !moving.contains(vmID) else { throw VMMoveRefusal.alreadyMoving }
            guard vm.hypervisorType == .qemu else {
                throw VMMoveRefusal.stays("only QEMU VMs can move while they run.")
            }
            guard vm.status != .error, vm.status != .unknown else {
                throw VMMoveRefusal.stays("its current state is not known.")
            }
            guard vm.status == .running, vm.desiredStatus == .running else {
                // One that was asked to start keeps its old status until its host reports it.
                guard vm.desiredStatus == .running else { throw VMMoveRefusal.stays("it is not running.") }
                throw VMMoveRefusal(.passing, "it is not running yet.")
            }
            guard vm.isConverged else {
                throw VMMoveRefusal(.passing, "an earlier change to it has not been applied yet.")
            }
            guard !vm.tpmEnabled else { throw VMMoveRefusal.stays("its TPM state is kept on its current host.") }
            guard vm.kernelPath?.isEmpty ?? true else {
                throw VMMoveRefusal.stays("it boots from a kernel file on its current host.")
            }
            guard !withCheckpoints.contains(vmID) else {
                throw VMMoveRefusal.stays("it has checkpoints, which are kept on its current host. Delete them first.")
            }

            let volumes = volumes[vmID] ?? []
            var localDisk: VMMigration.LocalDisk?
            for volume in volumes {
                let volumeID = try volume.requireID()
                if let pool = volume.pool, pool.mode == .local {
                    guard let source = vm.hypervisorId, let sourceID = UUID(uuidString: source),
                        diskSources.contains(sourceID), pool.backing == .filesystem,
                        pool.memberAgentIds.isEmpty || pool.memberAgentIds.contains(source),
                        localDisk == nil, !volume.readonly, volume.size > 0, !snapshots.contains(volumeID),
                        let rows = copies[volumeID], rows.count == 1, let replica = rows.first,
                        replica.agentId == source, replica.state == .healthy,
                        case .file(let file) = replica.diskAttachment?.value,
                        file.format.protocolValue == volume.format.rawValue
                    else {
                        throw VMMoveRefusal.stays(
                            "volume '\(volume.name)' is not in a Ceph pool and cannot be copied safely.")
                    }
                    localDisk = .init(
                        volumeID: volumeID, replicaID: try replica.requireID(), size: volume.size,
                        generation: volume.generation)
                } else if volume.pool?.mode != .ceph {
                    throw VMMoveRefusal.stays(
                        "volume '\(volume.name)' is not in a Ceph pool, so no other host can reach it.")
                }
                // Pool mode alone cannot authorize a shared-disk handoff.
                // Even a faulted replica still represents host-owned storage.
                guard volume.pool?.mode != .ceph || copies[volumeID] == nil else {
                    throw VMMoveRefusal.stays("volume '\(volume.name)' still has a local replica.")
                }
                guard volume.isConverged, volume.desiredStatus == .present, volume.restoreSnapshotID == nil,
                    !withPendingSnapshots.contains(try volume.requireID())
                else {
                    throw VMMoveRefusal(
                        .passing, "an earlier change to volume '\(volume.name)' has not been applied yet.")
                }
            }
            guard volumes.contains(where: { $0.volumeType == .boot }) else {
                throw VMMoveRefusal.stays("it has no boot volume.")
            }

            guard let sourceID = vm.hypervisorId.flatMap(UUID.init(uuidString:)), let source = sources[sourceID] else {
                throw VMMoveRefusal.stays("it is not placed on a host.")
            }
            for volume in volumes where volume.attachedAgentId != vm.hypervisorId {
                throw VMMoveRefusal(.passing, "volume '\(volume.name)' is not attached on its current host.")
            }
            guard source.isOnline(at: instant), !source.administrativelyOffline else {
                throw VMMoveRefusal(.passing, "its host is offline.")
            }
            guard source.supportsLiveMigration else {
                throw VMMoveRefusal.stays("live migration is not enabled on its host.")
            }
            let networks = networks[vmID] ?? []
            let hasInterfaces = !networks.isEmpty
            guard !hasInterfaces || source.supportsInterVMNetworking(at: instant) else {
                throw VMMoveRefusal.stays("its network exists only on its current host.")
            }
            let limits = networks.compactMap { networkLimits[$0] }
            if let refusal = limits.lazy.compactMap(\.controllerRefusal).first {
                throw VMMoveRefusal(.hosts, "\(refusal).")
            }
            return Subject(
                vm: vm, source: source, sourceID: sourceID, volumes: volumes, localDisk: localDisk,
                hasInterfaces: hasInterfaces,
                outdatedHosts: Set(limits.flatMap(\.outdated).map(\.id)))
        }
    }

    private static func diskHosts(_ ids: Set<UUID>, on db: any Database) async throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        let sql = try db.requireSQL()
        let rows = try await sql.raw(
            """
            SELECT id FROM agents WHERE id = ANY(\(bind: Array(ids)))
                AND protocol_session_id = inventory_session_id AND NOT administratively_offline
                AND protocol_agreed_capabilities::jsonb
                    @> to_jsonb(\(bind: AgentProtocolCompatibility.localDiskMigration)::text)
            """
        ).all()
        return Set(try rows.map { try $0.decode(column: "id", as: UUID.self) })
    }

    private static func requirements(for subject: Subject) -> VMPlacementRequirements {
        SchedulerService.placementRequirements(
            for: subject.vm, architecture: subject.source.cpuArchitecture,
            siteID: subject.hasInterfaces ? subject.source.$site.id : nil, diskBytes: subject.localDisk?.size ?? 0,
            keepingAdmission: true)
    }

    private func candidates(
        for subject: Subject, named targetAgentID: UUID?, on db: any Database
    ) async throws -> [SchedulableAgent] {
        let projectID = subject.vm.$project.id
        if let targetAgentID {
            guard let target = try await Agent.find(targetAgentID, on: db) else {
                throw Abort(.notFound, reason: "Target agent not found")
            }
            if let reason = try await refusal(of: target, for: subject, on: db) {
                throw Abort(.conflict, reason: "The chosen host cannot take this VM: \(reason).")
            }
        }
        let schedulable = await app.workloadPlacement.schedulableAgentsFromDatabase(serving: projectID, on: db)
        guard let targetAgentID else {
            return try Self.candidates(
                for: subject, among: schedulable, await TargetFacts.load(schedulable, serving: projectID, on: db))
        }
        let named = schedulable.filter { $0.id == targetAgentID.uuidString }
        guard !named.isEmpty else {
            throw Abort(.conflict, reason: "The chosen host cannot take this VM: its agent is not connected.")
        }
        return named
    }

    private static func candidates(
        for subject: Subject, among schedulable: [SchedulableAgent], _ targets: TargetFacts
    ) throws -> [SchedulableAgent] {
        var eligible: [SchedulableAgent] = []
        var reasons: Set<String> = []
        for host in schedulable where host.siteID == subject.source.$site.id && host.id != subject.sourceID.uuidString {
            guard let agent = UUID(uuidString: host.id).flatMap({ targets.agents[$0] }) else { continue }
            if let reason = try targets.refusal(of: agent, for: subject) {
                reasons.insert(reason)
            } else {
                eligible.append(host)
            }
        }
        guard !eligible.isEmpty else { throw VMMoveRefusal.noHost(because: reasons) }
        return eligible
    }

    private func refusal(of target: Agent, for subject: Subject, on db: any Database) async throws -> String? {
        try await TargetFacts.load([target], serving: subject.vm.$project.id, on: db).refusal(of: target, for: subject)
    }

    /// Everything that decides whether hosts can take the VMs of one project.
    private struct TargetFacts {
        let agents: [UUID: Agent]
        let diskTargets: Set<UUID>
        let serving: Set<UUID>
        /// The VMs of which a host may still hold something from an earlier move.
        let leftovers: [UUID: Set<UUID>]
        let instant: ClusterInstant

        static func load(
            _ hosts: [SchedulableAgent], serving projectID: UUID, on db: any Database
        ) async throws -> TargetFacts {
            let ids = hosts.compactMap { UUID(uuidString: $0.id) }
            return try await load(
                ids.isEmpty ? [] : Agent.query(on: db).filter(\.$id ~~ ids).all(), serving: projectID, on: db)
        }

        static func load(
            _ agents: [Agent], serving projectID: UUID, on db: any Database
        ) async throws -> TargetFacts {
            var byID: [UUID: Agent] = [:]
            for agent in agents { byID[try agent.requireID()] = agent }
            var leftovers: [UUID: Set<UUID>] = [:]
            for migration in try await VMMigration.involving(agentIDs: Array(byID.keys), on: db) {
                leftovers[migration.sourceAgentID, default: []].insert(migration.$vm.id)
                leftovers[migration.targetAgentID, default: []].insert(migration.$vm.id)
            }
            return TargetFacts(
                agents: byID, diskTargets: try await VMMigrationService.diskHosts(Set(byID.keys), on: db),
                serving: Set(try await agents.serving(projectID: projectID, on: db).compactMap(\.id)),
                leftovers: leftovers, instant: try await ClusterClock.read(on: db))
        }

        /// Why `target` cannot take the VM, or nil. Room for it is the scheduler's
        /// question. Worded to follow a colon.
        func refusal(of target: Agent, for subject: Subject) throws -> String? {
            let targetID = try target.requireID()
            guard targetID != subject.sourceID else { return "the VM already runs there" }
            guard target.$site.id == subject.source.$site.id else { return "it is in another site" }
            guard serving.contains(targetID) else {
                return "it does not serve the VM's organization or folder"
            }
            guard target.isOnline(at: instant), !target.administrativelyOffline else { return "it is offline" }
            guard !target.cordoned else { return "it is cordoned, so it takes no new work" }
            guard target.liveMigrationEndpoint != nil else { return "live migration is not enabled on it" }
            // Emulated and hardware-accelerated guests have different CPUs, also of the same type.
            guard subject.source.hypervisors.acceleratesQEMU == target.hypervisors.acceleratesQEMU else {
                return "only one of the two hosts has hardware acceleration"
            }
            // The guest keeps the CPU it booted with.
            if subject.vm.cpuType == .host {
                guard let model = subject.source.hostInfo?.cpuModel, model == target.hostInfo?.cpuModel else {
                    return "its CPU model differs from that of the VM's current host, whose own CPU the VM uses"
                }
            } else {
                guard let vendor = subject.source.hostInfo?.cpuVendor, vendor == target.hostInfo?.cpuVendor else {
                    return "its CPU is from another vendor than that of the VM's current host"
                }
                guard target.hypervisors.offers(subject.vm.cpuType) else {
                    return "it cannot run the VM's CPU type '\(subject.vm.cpuType.rawValue)'"
                }
            }
            guard !subject.hasInterfaces || target.supportsInterVMNetworking(at: instant) else {
                return "it cannot provide the VM's network"
            }
            guard !subject.outdatedHosts.contains(targetID) else {
                return "its agent is too old for the VM's network, which has no IPv4"
            }
            for volume in subject.volumes {
                if let pool = volume.pool, pool.mode == .local {
                    guard diskTargets.contains(targetID),
                        pool.memberAgentIds.isEmpty || pool.memberAgentIds.contains(targetID.uuidString)
                    else { return "it cannot receive a local disk in this pool" }
                }
                guard
                    StoragePool.agentCanReach(agent: target, pool: volume.pool, replicaAgentIds: [], at: instant)
                else { return "it cannot reach the VM's Ceph pool" }
                guard volume.ioLimits == nil || target.supportsVolumeIOLimits(at: instant) else {
                    return "it cannot apply the VM's volume I/O limits"
                }
            }
            guard leftovers[targetID]?.contains(try subject.vm.requireID()) != true else {
                return "it has not finished cleaning up after an earlier move of this VM"
            }
            return nil
        }
    }

    // MARK: - Cancel

    /// Asks for the move to stop. Whether it does depends on whether the guest
    /// has arrived already.
    ///
    /// - Parameter targetIsGone: the caller's word that the target host is off
    ///   for good. It stands in for the target's own answer, so it resumes a
    ///   guest that was already handed over. If the target does run the guest,
    ///   both copies write to the same disks.
    func cancel(_ id: UUID, targetIsGone: Bool = false, on db: any Database) async throws -> VMMigration {
        let cancelled = try await VMMigration.withLocked(id, on: db) {
            migration, vm, tx -> (migration: VMMigration, moved: GuestIdentityAudit.Subject?) in
            let instant = try await ClusterClock.read(on: tx)
            switch migration.status {
            case .running, .cancelling: break
            case .completing, .succeeded: throw Abort(.conflict, reason: "The VM has already moved.")
            case .reverting: throw Abort(.conflict, reason: "This move is already being undone.")
            case .failed, .cancelled: throw Abort(.conflict, reason: "This move has already ended.")
            }
            if targetIsGone {
                guard migration.localDisk == nil else {
                    throw Abort(.conflict, reason: "A local disk transfer requires the target's own verdict.")
                }
                if let target = try await Agent.find(migration.targetAgentID, on: tx), target.isOnline(at: instant) {
                    throw Abort(.conflict, reason: "The target host is online, so it can answer for itself.")
                }
                migration.targetPhase = .absent
            }
            migration.requestCancel(at: instant.date)
            return (migration, try await apply(migration, vm: vm, at: instant, on: tx))
        }
        guard let (cancelled, moved) = cancelled else { throw Abort(.notFound, reason: "Migration not found") }
        await audit(moved, by: cancelled)
        await settleReservation(cancelled)
        await ringDoorbells(cancelled)
        return cancelled
    }

    // MARK: - Progress

    /// Re-evaluates a locked migration and saves it, moving the VM to the
    /// target if the guest has arrived there.
    ///
    /// Returns the identity that such a move took from the source, for `audit`
    /// once the transaction has committed.
    func apply(
        _ migration: VMMigration, vm: VM, at instant: ClusterInstant, on tx: any Database
    ) async throws -> GuestIdentityAudit.Subject? {
        var moved: GuestIdentityAudit.Subject?
        if migration.advance(at: instant.date) {
            let source = migration.sourceAgentID.uuidString
            guard vm.hypervisorId == source else {
                throw Abort(.internalServerError, reason: "A migrating VM was placed elsewhere in the meantime")
            }
            let target = migration.targetAgentID.uuidString
            moved = try await GuestIdentityAudit.Subject.certified(.init(vm), on: tx)
            if let disk = migration.localDisk {
                guard let replica = try await VolumeReplica.find(disk.replicaID, on: tx),
                    replica.agentId == source, replica.$volume.id == disk.volumeID, replica.state == .healthy,
                    let volume = try await Volume.find(disk.volumeID, on: tx),
                    volume.$vm.id == migration.$vm.id, volume.generation == disk.generation, volume.size == disk.size
                else { throw VMMoveRefusal.changedMeanwhile }
                // Both agents require the same canonical path. Preserve the
                // replica identity, health and generation across the move.
                replica.agentId = target
                try await replica.save(on: tx)
            }
            vm.hypervisorId = target
            try await vm.save(on: tx)
            for volume in try await Volume.query(on: tx).filter(\.$vm.$id == vm.requireID()).sort(\.$id).all() {
                guard try await volume.lockAndRefresh(on: tx), volume.$vm.id == migration.$vm.id else {
                    throw Abort(.conflict, reason: "A migrating volume changed ownership during the move.")
                }
                volume.attachedAgentId = target
                volume.reconcilerAgentId = volume.id == migration.localDisk?.volumeID ? nil : target
                try await volume.save(on: tx)
            }
            app.logger.notice("A VM moved to another agent", metadata: metadata(migration))
        }
        try await migration.save(on: tx)
        if migration.finishedAt == instant.date {
            app.logger.notice(
                "A live migration ended",
                metadata: metadata(migration).merging(
                    [
                        "status": .string(migration.status.rawValue),
                        "error": .string(migration.error ?? ""),
                    ], uniquingKeysWith: { _, new in new }))
        }
        return moved
    }

    func audit(_ moved: GuestIdentityAudit.Subject?, by migration: VMMigration) async {
        guard let moved else { return }
        await GuestIdentityAudit.invalidated(
            moved, because: .placementChanged, newAgentID: migration.targetAgentID.uuidString, app: app)
    }

    /// The reservation stands in for a guest that no report accounts for. Once
    /// the guest is on the target, or never will be, it has to go.
    func settleReservation(_ migration: VMMigration) async {
        guard migration.status != .running, migration.status != .cancelling, let id = migration.id else { return }
        await app.coordination.releaseReservation(
            agentId: migration.targetAgentID.uuidString, vmId: id.uuidString)
    }

    func ringDoorbells(_ migration: VMMigration) async {
        await app.agentService.syncDesiredState(agentId: migration.sourceAgentID.uuidString)
        await app.agentService.syncDesiredState(agentId: migration.targetAgentID.uuidString)
    }

    func metadata(_ migration: VMMigration) -> Logger.Metadata {
        [
            "strato.vm.id": .string(migration.$vm.id.uuidString),
            "migrationId": .string(migration.id?.uuidString ?? ""),
            "strato.agent.source.id": .string(migration.sourceAgentID.uuidString),
            "strato.agent.target.id": .string(migration.targetAgentID.uuidString),
        ]
    }

    // MARK: - Sweep

    /// Acts on deadlines. Each row is judged under its own lock, so replicas
    /// may run this at the same time.
    func sweep(at instant: ClusterInstant) async {
        let overdue: [UUID]
        do {
            overdue = try await VMMigration.query(on: app.db)
                .filter(\.$status ~~ [.running, .completing, .reverting])
                .filter(\.$deadline <= instant.date)
                .all().compactMap(\.id)
        } catch {
            app.logger.error("Live migration sweep failed: \(error)")
            return
        }
        for id in overdue {
            do {
                let outcome = try await VMMigration.withLocked(id, on: app.db) {
                    migration, vm, tx -> (migration: VMMigration, moved: GuestIdentityAudit.Subject?)? in
                    guard migration.expire(at: instant.date) else { return nil }
                    return (migration, try await apply(migration, vm: vm, at: instant, on: tx))
                }
                guard let (expired, moved) = outcome ?? nil else { continue }
                await audit(moved, by: expired)
                await settleReservation(expired)
                await ringDoorbells(expired)
            } catch {
                // The others have deadlines of their own.
                app.logger.error(
                    "Could not act on a live migration's deadline",
                    metadata: ["migrationId": .string(id.uuidString), "error": .string("\(error)")])
            }
        }
    }
}
