import Foundation
import Logging
import StratoAgentCore
import StratoAgentDomainXML
import StratoAgentKit
import StratoAgentSPIFFE
import StratoShared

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

    // MARK: Source

    func beginOutgoing(migrationId: UUID, vmId: String) async throws -> any OutgoingMigration {
        guard try pendingBackup()?.vm.uuidString != vmId else {
            throw LiveMigrationError.notEligible("a volume backup owns the VM")
        }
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
        return try await requireLibvirt().beginOutgoingMigration(vmId: vmId) { domainXML, persistentXML, cookie in
            LiveMigrationOffer(
                migrationId: migrationId, vmId: vmId, domainXML: domainXML, persistentXML: persistentXML,
                cookie: cookie, vmDirectory: vmDirectory, chassisName: chassisName, cpuFeatures: cpuFeatures,
                entry: entry, seedISO: seedISO)
        }
    }

    func abortOutgoing(_ vmId: String) async { await libvirtService?.abortMigration(vmId: vmId) }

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
        guard try pendingBackup()?.vm.uuidString != vmId, manifestReadFailure == nil,
            migratingEntry(vmId) == nil, quarantinedWorkloads[vmId] == nil
        else {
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

    /// The VM's volumes as this host reaches them. Only shared storage
    /// qualifies: nothing here copies a disk.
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
            guard let state = states[id], case .ceph = state.storage.value else {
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
