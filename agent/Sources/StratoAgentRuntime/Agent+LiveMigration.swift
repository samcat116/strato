import Foundation
import Logging
import StratoAgentCore
import StratoAgentDomainXML
import StratoAgentKit
import StratoAgentSPIFFE
import StratoShared

struct MigrationArrivalInventory: Sendable {
    let rawState: Int32
    let persistent: String
    let current: String
}

/// This host's side of a live migration (STR-13): what `LiveMigrationCoordinator`
/// decides, carried out against the hypervisor, the network, the storage client
/// and the manifest.
extension Agent: LiveMigrationHost {
    /// The port a migration source dials unless the configuration names one.
    static let defaultLiveMigrationPort = 16510

    func makeLiveMigrationCoordinator() -> LiveMigrationCoordinator {
        LiveMigrationCoordinator(
            host: self,
            journal: LiveMigrationJournal(
                path: (configuration.vmStoragePath as NSString)
                    .appendingPathComponent(LiveMigrationJournal.fileName),
                logger: logger),
            group: eventLoopGroup, logger: logger)
    }

    /// Where this host can receive a guest, or nil when it cannot take part.
    /// Asked at every registration, because the overlay can come up later than
    /// the agent does.
    func refreshLiveMigrationEndpoint(qemuAvailable: Bool) async -> String? {
        let endpoint = qemuAvailable ? await resolveLiveMigrationEndpoint() : nil
        await liveMigrations?.setListenEndpoint(endpoint)
        return endpoint?.description
    }

    private func resolveLiveMigrationEndpoint() async -> PeerEndpoint? {
        guard configuration.liveMigrationEnabled, !isSimulationMode, effectiveNetworkMode == .ovn,
            networkServiceConnected,
            libvirtService != nil, let liveMigrations, let networkService
        else { return nil }
        guard await !liveMigrations.journalUnreadable else { return nil }
        do {
            // Proves that the overlay is up and has a name for this host.
            _ = try await networkService.chassisName()
            if let configured = configuration.liveMigrationEndpoint { return configured }
            return PeerEndpoint(host: try await networkService.overlayAddress(), port: Self.defaultLiveMigrationPort)
        } catch {
            logger.warning(
                "This host cannot take part in live migrations",
                metadata: ["reason": .string(error.localizedDescription)])
            return nil
        }
    }

    func applyLiveMigrations(_ message: DesiredStateMessage) async {
        let volumes = Dictionary(
            message.vms.values.map { ($0.vmID, $0.spec.volumes.values.map(\.volumeID)) },
            uniquingKeysWith: { first, _ in first })
        await liveMigrations?.apply(message.migrations.values) { migration in
            migration.hasVm ? migration.volumes.values.map(\.volumeID) : volumes[migration.vmID] ?? []
        }
    }

    // MARK: - LiveMigrationHost

    func currentSVID() async throws -> X509SVID {
        guard let svidManager else { throw AgentError.spiffeConfigurationError("no SVID is available yet") }
        return try await svidManager.getSVID()
    }

    func waitForVMLane(_ vmId: String) async { await messageQueue.waitForQueuedWork(key: vmId) }

    func guestPresence(_ vmId: String) async throws -> MigratingGuestPresence {
        try await requireLibvirt().migrationPresence(vmId: vmId)
    }

    func liveMigrationsDidChange() async { await observedStateTrigger?.signal() }

    private func requireLibvirt() throws -> LibvirtService {
        guard let libvirtService else {
            throw LiveMigrationError.notEligible("this host does not run QEMU through libvirt")
        }
        return libvirtService
    }

    private func migratingEntry(_ vmId: String) -> VMManifestEntry? { managedVMs[vmId] ?? orphanedVMs[vmId] }

    /// Normal adoption is frozen until ownership commits. Observe the
    /// recovered target without adopting, starting or releasing either copy.
    func recoveredArrivalStatus(
        _ vmId: String, probe: (String) async throws -> MigrationArrivalInventory?
    ) async -> VMStatus {
        guard let moves = liveMigrations, let record = await moves.localArrival(for: vmId),
            let disk = record.localDisk, let backend = storageBackend as? FileSystemStorageBackend,
            manifestReadFailure == nil, quarantinedWorkloads[vmId] == nil,
            let entry = orphanedVMs[vmId], entry.hypervisorType == .qemu,
            let volume = entry.spec.volumes.values.first(where: { $0.volumeID == disk.id.uuidString })
        else { return .unknown }
        let holders = (Array(managedVMs.values) + Array(orphanedVMs.values))
            .flatMap(\.spec.volumes.values).filter { $0.volumeID == disk.id.uuidString }
        guard holders.count == 1 else { return .unknown }
        do {
            guard let inventory = try await probe(vmId),
                let state = LibvirtDomain.State(rawValue: inventory.rawState),
                state == .running || state == .blocked || state == .shutoff,
                try DomainMigrationXML.copyTarget(in: inventory.current, volume: volume, vmId: vmId)
                    == DomainMigrationXML.copyTarget(in: inventory.persistent, volume: volume, vmId: vmId),
                try await backend.ownsMigrationDisk(disk, move: record.id, attachment: volume.attachment),
                await moves.localArrival(for: vmId)?.id == record.id
            else { return .unknown }
            return state.vmStatus
        } catch {
            return .unknown
        }
    }

    // MARK: Source

    func prepareLocalSource(_ disk: MigrationDisk, vmId: String, move: UUID) async throws {
        guard LocalMigrationSettings.enabled, let backend = storageBackend as? FileSystemStorageBackend,
            let entry = migratingEntry(vmId),
            let volume = entry.spec.volumes.values.first(where: { $0.volumeID == disk.id.uuidString })
        else { throw LiveMigrationError.notEligible("no managed local migration source") }
        await messageQueue.waitForQueuedWork(key: "volume/" + disk.id.uuidString)
        guard case .file(let file) = volume.attachment.value, file.format == disk.format else {
            throw LiveMigrationError.notEligible("the local disk no longer matches the copy plan")
        }
        _ = try await backend.stageMigrationDisk(disk, move: move, source: volume.attachment)
    }

    func finishLocalDisk(_ disk: MigrationDisk, move: UUID, remove: Bool, source: Bool) async throws {
        guard let backend = storageBackend as? FileSystemStorageBackend else {
            throw LiveMigrationError.notEligible("local migration storage is unavailable")
        }
        try await backend.finishMigrationDisk(disk, move: move, remove: remove, source: source)
        if remove {
            volumeSizes[disk.id.uuidString] = nil
            volumeCommittedSizes[disk.id.uuidString] = nil
        }
    }

    func beginOutgoing(migrationId: UUID, vmId: String) async throws -> any OutgoingMigration {
        guard let entry = migratingEntry(vmId), entry.hypervisorType == .qemu else {
            throw LiveMigrationError.notEligible("this host does not run the VM under QEMU")
        }
        let vmDirectory = VMDirectoryLayout.directory(vmStoragePath: configuration.vmStoragePath, vmId: vmId)
        let seedPath = VMDirectoryLayout.cloudInitISO(vmDirectory: vmDirectory)
        let seedISO =
            FileManager.default.fileExists(atPath: seedPath)
            ? try Data(contentsOf: URL(fileURLWithPath: seedPath)) : nil
        let chassisName = entry.spec.networks.values.isEmpty ? nil : try await networkService?.chassisName()
        let cpuFeatures = HostCPUFeatures.current().sorted()
        let local = entry.spec.volumes.values.filter { if case .file = $0.attachment.value { true } else { false } }
        let planned = await liveMigrations?.localDisk(for: migrationId)
        guard local.count == (planned == nil ? 0 : 1), local.first?.volumeID == planned?.id.uuidString else {
            throw LiveMigrationError.notEligible("local disks differ from the migration assignment")
        }
        return try await requireLibvirt().beginOutgoingMigration(
            vmId: vmId, move: migrationId, local: local.first
        ) { domainXML, persistentXML, cookie in
            LiveMigrationOffer(
                migrationId: migrationId, vmId: vmId, domainXML: domainXML, persistentXML: persistentXML,
                cookie: cookie, vmDirectory: vmDirectory, chassisName: chassisName, cpuFeatures: cpuFeatures,
                entry: entry, seedISO: seedISO)
        }
    }

    func resumeGuest(_ vmId: String) async throws {
        try await requireLibvirt().resumeVM(vmId: vmId)
        await sendVMLog(
            vmId: vmId, level: .warning, eventType: .operation,
            message: "Live migration did not complete; the VM continues on this host", operation: "migrate")
    }

    func releaseGuest(_ vmId: String) async throws {
        try await forgetGuest(vmId)
        await sendVMLog(
            vmId: vmId, level: .info, eventType: .operation, message: "VM moved to another host by live migration",
            operation: "migrate")
    }

    /// Removes the guest from this host and nothing it shares with the other:
    /// not its disks, not its logical switch ports. The manifest entry goes
    /// last, since it is what a retry reads the rest from.
    private func forgetGuest(_ vmId: String, returningPorts: Bool = false) async throws {
        try await requireLibvirt().deleteVM(vmId: vmId)
        if let entry = migratingEntry(vmId) {
            let networks = entry.spec.networks.values
            try await networkOrchestrator.releaseLocalPorts(vmId: vmId, networks: networks)
            // Only now: with the restriction gone, OVN lets any chassis that
            // has a device claim the port.
            if returningPorts {
                try await networkOrchestrator.clearPortHandoff(vmId: vmId, networks: networks, as: .target)
            }
        }
        guestInfoCache[vmId] = nil
        guestAgentObservationCache[vmId] = nil
        guestConfigObservationCache[vmId] = nil
        memoryStatsCache[vmId] = nil
        managedVMs[vmId] = nil
        orphanedVMs[vmId] = nil
        releaseVsockCID(vmId)
        guard persistManifest() else { throw LiveMigrationError.manifestUnwritable }
        if let id = UUID(uuidString: vmId) {
            await metadataStore.withdraw(id, generation: 0, because: .tornDown)
        }
    }

    // MARK: Target

    func canReceive(_ vmId: String) async throws -> Bool {
        guard manifestReadFailure == nil, migratingEntry(vmId) == nil, quarantinedWorkloads[vmId] == nil else {
            return false
        }
        return try await guestPresence(vmId) == .absent
    }

    func prepareIncoming(_ desired: DesiredVMMigration, offer: LiveMigrationOffer) async throws
        -> any IncomingMigration
    {
        let vmId = offer.vmId
        guard desired.hasVm, desired.vm.hypervisorType == .qemu, offer.entry.hypervisorType == .qemu else {
            throw LiveMigrationError.notEligible("only QEMU VMs can be live-migrated")
        }
        if try DomainMigrationXML.usesHostCPU(offer.domainXML) {
            let missing = HostCPUFeatures.missing(from: HostCPUFeatures.current(), neededBy: offer.cpuFeatures)
            guard missing.isEmpty else { throw LiveMigrationError.missingCPUFeatures(missing) }
        }
        let libvirt = try requireLibvirt()

        if let state = desired.volumes.values.first(where: { MigrationDisk($0) != nil }) {
            guard let local = offer.entry.spec.volumes.values.first(where: { $0.volumeID == state.volumeID }),
                try DomainMigrationXML.copyTarget(in: offer.domainXML, volume: local)
                    == DomainMigrationXML.copyTarget(in: offer.persistentXML, volume: local)
            else { throw LiveMigrationError.notEligible("the local disk mapping changed") }
        }
        let volumes = try await incomingVolumes(desired, running: offer.entry.spec)
        // The guest arrives with the size it is running with, which is what
        // this host has to account for and what the next sync diffs against.
        var spec = desired.vm.spec.withVolumes(volumes)
        spec.cpus = offer.entry.spec.cpus
        spec.maxCpus = offer.entry.spec.maxCpus
        spec.memoryBytes = offer.entry.spec.memoryBytes
        spec.maxMemoryBytes = offer.entry.spec.maxMemoryBytes

        // In the manifest before anything exists on the host, so that neither a
        // failure nor a restart can leave something nobody would clean up.
        // `discardIncoming` takes all of it back.
        try await admitIncoming(vmId, spec: spec, running: offer.entry)
        let networks = spec.networks.values
        let attachments = try await networkOrchestrator.prepareIncomingAttachments(
            vmId: vmId, networks: networks,
            metadataDenied: desired.vm.hasMetadata && !desired.vm.metadata.isServiceEnabled,
            from: offer.chassisName)
        let taps = try attachments.map { attachment in
            guard case .tap(let interface) = attachment.attachment else {
                throw LiveMigrationError.notEligible("a network interface of the VM has no overlay port on this host")
            }
            return interface
        }
        if let id = UUID(uuidString: vmId) {
            await metadataStore.admit(desired.vm.optionalMetadata, generation: desired.vm.generation, for: id)
        }
        return try await libvirt.prepareIncomingMigration(
            vmId: vmId, spec: spec, offer: offer, vsockCID: migratingEntry(vmId)?.vsockCID,
            attachments: Dictionary(
                volumes.map { ($0.volumeID, $0.attachment) }, uniquingKeysWith: { first, _ in first }),
            tapInterfaces: Set(taps))
    }

    /// Resolve RBD locally and reserve an exclusive empty file for the NBD mirror.
    private func incomingVolumes(_ desired: DesiredVMMigration, running: VMSpec) async throws -> [VolumeSpec] {
        let states = Dictionary(
            desired.volumes.values.map { (validatedProtocolUUID($0.volumeID), $0) },
            uniquingKeysWith: { first, _ in first })
        let policies = Dictionary(
            running.volumes.values.map { (validatedProtocolUUID($0.volumeID), $0.optionalAppliedBlockPolicy) },
            uniquingKeysWith: { first, _ in first })
        var volumes: [VolumeSpec] = []
        for volume in desired.vm.spec.volumes.values {
            let id = validatedProtocolUUID(volume.volumeID)
            guard let state = states[id] else { throw LiveMigrationError.unexpectedMessage }
            if let disk = MigrationDisk(state) {
                guard LocalMigrationSettings.enabled, let backend = storageBackend as? FileSystemStorageBackend,
                    let move = UUID(uuidString: desired.migrationID),
                    let offered = running.volumes.values.first(where: { $0.volumeID == volume.volumeID }),
                    case .file(let file) = offered.attachment.value,
                    file.path == (await backend.volumePath(volumeId: volume.volumeID, format: disk.format)),
                    file.format == disk.format
                else { throw LiveMigrationError.notEligible("the target requires the same managed disk layout") }
                await messageQueue.waitForQueuedWork(key: "volume/" + volume.volumeID)
                let reservation = HostReservation(diskBytes: disk.size)
                let claim = try capacityAdmissionLedger.claim(
                    reservation, desiredWorkloadReservation: reservation, snapshot: await rawHostCapacitySnapshot(),
                    agentName: initialAgentID, workloadID: "volume:" + volume.volumeID)
                defer { capacityAdmissionLedger.release(claim) }
                var realized = volume
                realized.attachment = try await backend.stageMigrationDisk(disk, move: move, source: nil)
                try await backend.prepareAttachmentForQEMU(realized.attachment)
                volumeCommittedSizes[volume.volumeID] = disk.size
                volumes.append(realized.withAppliedBlockPolicy(policies[id] ?? nil))
                continue
            }
            guard case .ceph = state.storage.value else {
                throw LiveMigrationError.notEligible("volume \(volume.volumeID) is not on storage both hosts share")
            }
            let backend = try await requireStorageBackend(volumeId: volume.volumeID, desired: state)
            guard let disk = try await backend.inspectVolume(volumeId: volume.volumeID) else {
                throw LiveMigrationError.notEligible("this host cannot find volume \(volume.volumeID) in its pool")
            }
            try await backend.prepareAttachmentForQEMU(disk)
            var realized = volume
            realized.attachment = disk
            // The running guest keeps the policy it was started with.
            volumes.append(realized.withAppliedBlockPolicy(policies[id] ?? nil))
        }
        return volumes
    }

    /// Reserves this host's capacity and a vsock context ID for the VM and
    /// writes both down with it.
    private func admitIncoming(_ vmId: String, spec: VMSpec, running: VMManifestEntry) async throws {
        func entry(cid: UInt32?) -> VMManifestEntry {
            var entry = VMManifestEntry(
                hypervisorType: .qemu, spec: spec,
                realizedMemoryReservationBytes: running.realizedMemoryReservationBytes, vsockCID: cid,
                appliedEdges: running.appliedEdges)
            entry.pendingEdges = running.pendingEdges
            return entry
        }
        let reservation = VMHostReservation.forManifestEntry(
            entry(cid: nil), architecture: .current, qemuOverheadBytes: configuration.qemuMemoryOverheadBytes)
        let claim = try capacityAdmissionLedger.claim(
            reservation, desiredWorkloadReservation: reservation, snapshot: await rawHostCapacitySnapshot(),
            agentName: initialAgentID, workloadID: vmId)
        defer { capacityAdmissionLedger.release(claim) }
        let lease = try vsockCIDs.lease(for: vmId, needsHostCID: spec.needsGuestVsock)
        managedVMs[vmId] = entry(cid: lease.cid)
        guard persistManifest() else {
            managedVMs[vmId] = nil
            vsockCIDs.rollBack(lease)
            throw LiveMigrationError.manifestUnwritable
        }
    }

    func guestArrived(_ vmId: String) async {
        guard let entry = migratingEntry(vmId) else { return }
        do {
            try await networkOrchestrator.completePortHandoff(vmId: vmId, networks: entry.spec.networks.values)
        } catch {
            // OVN lets the port through here once the guest has announced
            // itself, with or without this. `migrationClosed` settles it.
            logger.warning(
                "Could not finish moving a migrated VM's ports",
                metadata: ["strato.vm.id": .string(vmId), "error": .string(error.localizedDescription)])
        }
        do {
            // The memory ceiling came from the source, whose allowance for
            // QEMU itself may differ from this host's.
            _ = try await libvirtService?.adoptVM(vmId: vmId, spec: entry.spec)
        } catch {
            logger.warning(
                "Could not apply this host's limits to a migrated VM",
                metadata: ["strato.vm.id": .string(vmId), "error": .string(error.localizedDescription)])
        }
        await sendVMLog(
            vmId: vmId, level: .info, eventType: .operation, message: "VM arrived by live migration",
            operation: "migrate")
    }

    func discardIncoming(_ vmId: String) async throws {
        try await forgetGuest(vmId, returningPorts: true)
    }

    func migrationClosed(_ record: LiveMigrationRecord) async throws {
        guard let entry = migratingEntry(record.vmId) else { return }
        try await networkOrchestrator.clearPortHandoff(
            vmId: record.vmId, networks: entry.spec.networks.values, as: record.role)
    }
}
