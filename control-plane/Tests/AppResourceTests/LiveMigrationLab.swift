import AppTestSupport
import Crypto
import Fluent
import Foundation
import StratoShared
import Testing
import Vapor

@testable import App

/// A VM on Ceph and the hosts that it can move between, without agents: the
/// tests report for them.
struct LiveMigrationLab {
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
        holdsVolume: Bool = false, attachment: DiskAttachment? = nil
    ) async throws -> ObservedStateApplier.UnrecognizedOutcome {
        var message = ObservedStateReport(
            agentId: agent,
            vms: try vmStatus.map {
                [ObservedVMState(vmId: try vmID, status: $0, observedGeneration: 1)]
            } ?? [],
            resources: LiveMigrationLab.resources,
            unrecognized: unrecognized,
            volumes: holdsVolume
                ? [
                    ObservedVolumeState(
                        volumeId: try volume.requireID(), present: true, attachment: attachment,
                        sizeBytes: attachment == nil ? nil : volume.size,
                        attachedVMId: try vmID, observedGeneration: 0)
                ]
                : [])
        if let migration {
            var side = ObservedVMMigration()
            side.migrationID = try migration.requireID().uuidString
            side.vmID = migration.$vm.id.uuidString
            side.role = migration.sourceAgentID.uuidString == agent ? .source : .target
            side.phase = phase
            if let error { side.lastError = error }
            message.migrations.values = [side]
        }
        return try await app.observedStateApplier.apply(message, at: .testing(Date()))
    }

    /// Lets both hosts report what they do in a move that works.
    func arrive(_ migration: VMMigration) async throws {
        let vmID = migration.$vm.id
        for (agent, role, phase) in [
            (migration.targetAgentID, VMMigrationRole.target, VMMigrationPhase.arrived),
            (migration.sourceAgentID, .source, .released), (migration.targetAgentID, .target, .arrived),
        ] {
            // What else runs on the host is reported as well, or it would count as lost.
            let others = try await VM.query(on: app.db).filter(\.$hypervisorId == agent.uuidString)
                .filter(\.$id != vmID).all().map { (try $0.requireID(), $0.status) }
            let vms = role == .target ? others + [(vmID, .running)] : others
            let volumeIDs = try await Volume.query(on: app.db).filter(\.$vm.$id ~~ vms.map(\.0)).all().compactMap(\.id)
            var message = ObservedStateReport(
                agentId: agent.uuidString,
                vms: vms.map { ObservedVMState(vmId: $0.0, status: $0.1, observedGeneration: 1) },
                resources: Self.resources,
                volumes: volumeIDs.map { ObservedVolumeState(volumeId: $0, present: true, observedGeneration: 1) })
            var side = ObservedVMMigration()
            side.migrationID = try migration.requireID().uuidString
            side.vmID = vmID.uuidString
            side.role = role
            side.phase = phase
            message.migrations.values = [side]
            try await app.observedStateApplier.apply(message, at: .testing(Date()))
        }
    }

    /// Another VM like the first one, on the same host.
    func addVM(_ name: String) async throws -> VM {
        let vm = try await builder.createVM(name: name, project: fixture.project)
        vm.hypervisorId = source
        vm.setStatus(.running)
        vm.desiredStatus = .running
        vm.generation = 1
        vm.observedGeneration = 1
        try await vm.save(on: app.db)
        let disk = try await builder.createVolume(
            name: "\(name)-root", project: fixture.project, format: .raw, volumeType: .boot, status: .attached,
            generation: 1, observedGeneration: 1, poolID: volume.$pool.id, vmID: try vm.requireID(),
            deviceName: "disk0", bootOrder: 0, attachedAgentID: source, createdBy: user)
        disk.reconcilerAgentId = source
        disk.diskAttachment = volume.diskAttachment
        try await disk.save(on: app.db)
        return vm
    }

    static let resources = AgentResources(
        totalCPU: 16, availableCPU: 16, totalMemory: 1 << 34, availableMemory: 1 << 34,
        totalDisk: 1 << 40, availableDisk: 1 << 40)

    static func registerHost(
        _ name: String, on app: Application, builder: TestDataBuilder, siteID: UUID,
        cpuModel: String = "EPYC 9354", cpuVendor: String = "AuthenticAMD", cpuTypes: [String]? = nil,
        accelerated: Bool = true, endpoint: String? = "host:16510", ceph: Bool = true,
        localMigration: Bool = false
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
            protocolCapabilities: localMigration ? [AgentProtocolCompatibility.localDiskMigration] : [],
            hostInfo: HostInfo(cpuModel: cpuModel, cpuVendor: cpuVendor),
            dependencyObservations: [
                healthy(.libvirt, .compute, [.qemuPlacement]),
                healthy(.ovnOvs, .networking, [.overlayNetworking, .networkResolver]),
            ] + (ceph ? [healthy(.cephClient, .storage, [.cephVolumes])] : []),
            siteID: siteID)
    }
}

/// Two alike hosts in one site, and a running VM on Ceph on the first.
func withLiveMigrationLab(localMigration: Bool = false, _ test: (LiveMigrationLab) async throws -> Void) async throws {
    try await withProjectApp(prefix: "move") { app, builder, fixture in
        let reservations = InMemoryCoordinationStore()
        app.coordination = CoordinationService(store: reservations, logger: app.logger)
        app.secretsEncryption = SecretsEncryptionService(key: SymmetricKey(size: .bits256))
        let site = try await builder.placementSite(for: fixture.project)
        let siteID = try site.requireID()
        let source = try await LiveMigrationLab.registerHost(
            "source", on: app, builder: builder, siteID: siteID, localMigration: localMigration)
        let target = try await LiveMigrationLab.registerHost(
            "target", on: app, builder: builder, siteID: siteID, localMigration: localMigration)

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
            LiveMigrationLab(
                app: app, builder: builder, fixture: fixture, user: fixture.user, site: site, source: source,
                target: target, vm: vm, volume: volume, reservations: reservations))
    }
}
