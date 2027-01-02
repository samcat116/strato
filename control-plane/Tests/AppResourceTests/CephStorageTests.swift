import Crypto
import Fluent
import FluentPostgresDriver
import Foundation
import NIOPosix
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("External Ceph Storage Tests", .serialized, .postgresFixture)
final class CephStorageTests {
    private struct CreateVMBody: Content {
        let name: String
        let imageId: UUID
        let projectId: UUID
        let disk: Int64
        let poolId: UUID
        let networkName: String
        let hypervisorType: HypervisorType
    }

    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let user: User
        let organization: Organization
        let project: Project
        let site: Site
        let token: String
        let encryption: SecretsEncryptionService
    }

    private func withFixture(
        _ test: (Fixture) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            try await app.autoMigrate()
            let encryption = SecretsEncryptionService(key: SymmetricKey(size: .bits256))
            app.secretsEncryption = encryption

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "ceph-admin", email: "ceph-admin@example.com",
                displayName: "Ceph Admin", isSystemAdmin: true)
            let organization = try await builder.createOrganization(name: "Ceph Org")
            user.currentOrganizationId = try organization.requireID()
            try await user.save(on: app.db)
            let project = try await builder.createProject(
                name: "Ceph Project", description: "External RBD", organization: organization)
            let site = try await builder.placementSite(for: project)
            let token = try await user.generateAPIKey(on: app.db)
            try await test(
                Fixture(
                    app: app, builder: builder, user: user, organization: organization,
                    project: project, site: site, token: token, encryption: encryption))
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("Ceph handlers preserve site lookup errors and use the shared forbidden reason")
    func resourceAuthorizationErrors() async throws {
        try await withFixture { fixture in
            let siteID = try fixture.site.requireID()
            let outsider = try await fixture.builder.createUser(
                username: "ceph-outsider", email: "ceph-outsider@example.com")
            let cases: [(String, User?, HTTPStatus, String)] = [
                ("invalid", nil, .badRequest, "Invalid site ID"),
                (UUID().uuidString, nil, .unauthorized, "Not authenticated"),
                (UUID().uuidString, outsider, .notFound, "Site not found"),
                (siteID.uuidString, outsider, .forbidden, "Insufficient permissions for this operation"),
                (siteID.uuidString, fixture.user, .notFound, "Ceph cluster not registered"),
            ]
            for (rawID, user, status, reason) in cases {
                let req = Request(application: fixture.app, on: fixture.app.eventLoopGroup.any())
                req.parameters.set("siteId", to: rawID)
                if let user { req.auth.login(user) }
                do {
                    _ = try await CephStorageController().getCluster(req: req)
                    Issue.record("Expected Ceph authorization or cluster lookup error")
                } catch let abort as any AbortError {
                    #expect(abort.status == status)
                    #expect(abort.reason == reason)
                }
            }
            for operation in 0..<3 {
                let req = Request(application: fixture.app, on: fixture.app.eventLoopGroup.any())
                req.parameters.set("siteId", to: siteID.uuidString)
                req.auth.login(outsider)
                do {
                    switch operation {
                    case 0:
                        _ = try await CephStorageController().createCluster(req: req)
                    case 1:
                        _ = try await CephStorageController().updateCluster(req: req)
                    default:
                        _ = try await CephStorageController().deleteCluster(req: req)
                    }
                    Issue.record("Expected Ceph management denial")
                } catch let abort as any AbortError {
                    #expect(abort.status == .forbidden)
                    #expect(abort.reason == "Insufficient permissions for this operation")
                }
            }
        }
    }

    private func clusterPath(_ fixture: Fixture) throws -> String {
        "/api/sites/\(try fixture.site.requireID())/ceph-cluster"
    }

    private func accessPath(_ fixture: Fixture, project: Project? = nil) throws -> String {
        "\(try clusterPath(fixture))/projects/\(try (project ?? fixture.project).requireID())"
    }

    @discardableResult
    private func registerCluster(_ fixture: Fixture) async throws -> CephClusterResponse {
        var created: CephClusterResponse?
        try await fixture.app.test(.POST, try clusterPath(fixture)) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            try req.content.encode(
                CreateExternalCephClusterRequest(
                    fsid: "8E77B2A2-C81F-42B6-8F88-5D5FDF54A62A",
                    monEndpoints: [
                        "v2:mon-a.example:3300", "v2:mon-a.example:3300",
                        "v2:[2001:db8::10]:3300",
                    ],
                    clientName: "client.strato-observer",
                    keyring: "[client.strato-observer]\nkey = observer-secret\n"))
        } afterResponse: { response in
            #expect(response.status == .created)
            #expect(!response.body.string.contains("observer-secret"))
            #expect(!response.body.string.contains("keyringSecretRef"))
            created = try response.content.decode(CephClusterResponse.self)
        }
        return try #require(created)
    }

    @discardableResult
    private func configureAccess(
        _ fixture: Fixture,
        project: Project? = nil,
        clientName: String = "client.project-a",
        keyring: String? = """
            [client.project-a]
            key = project-secret
            caps mon = "profile rbd"
            caps mgr = "profile rbd pool=rbd namespace=project-a"
            caps osd = "profile rbd pool=rbd namespace=project-a"
        """,
        poolName: String = "project-a-rbd",
        namespace: String = "project-a",
        cephxRevoked: Bool? = nil
    ) async throws -> CephProjectAccessResponse {
        var configured: CephProjectAccessResponse?
        try await fixture.app.test(.PUT, try accessPath(fixture, project: project)) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            try req.content.encode(
                UpsertCephProjectAccessRequest(
                    clientName: clientName, keyring: keyring,
                    storagePoolName: poolName, cephPoolName: "rbd", namespace: namespace,
                    cephxRevoked: cephxRevoked))
        } afterResponse: { response in
            #expect(response.status == .ok)
            #expect(!response.body.string.contains("project-secret"))
            #expect(!response.body.string.contains("keyringSecretRef"))
            configured = try response.content.decode(CephProjectAccessResponse.self)
        }
        return try #require(configured)
    }

    private func runtimeCredentialID(
        _ access: CephProjectAccessResponse, fixture: Fixture
    ) async throws -> UUID {
        let accessID = try #require(access.id)
        return try #require(
            await CephProjectAccess.find(accessID, on: fixture.app.db)
        )
        .$keyringSecret.id
    }

    private func registerCephAgent(
        _ fixture: Fixture, name: String,
        hypervisorType: HypervisorType = .qemu,
        architecture: CPUArchitecture = .current,
        cephCapable: Bool = true,
        imageBases: Bool = false,
        overlayNetworking: Bool = false,
        liveClones: Bool = false,
        availableDisk: Int64 = 1 << 40
    ) async throws -> String {
        let now = Date()
        let message = AgentRegisterMessage(
            agentId: name,
            hostname: "\(name).example",
            version: "test",
            resources: AgentResources(
                totalCPU: 16, availableCPU: 16,
                totalMemory: 1 << 34, availableMemory: 1 << 34,
                totalDisk: 1 << 40, availableDisk: availableDisk),
            architecture: architecture,
            hypervisors: [
                HypervisorSupport(
                    type: hypervisorType, available: true, accelerated: true)
            ],
            networkCapability: hypervisorType == .firecracker || overlayNetworking ? .overlay : .userMode,
            protocolOffer: .with {
                $0.major = UInt32(Int(AgentProtocolCompatibility.major))
                $0.capabilities =
                    (imageBases ? [AgentProtocolCompatibility.cephImageBase] : [])
                    + (liveClones ? [AgentProtocolCompatibility.cephLiveClone] : [])
                    + [AgentProtocolCompatibility.volumeRestore]
            },
            metadataServiceCapable: hypervisorType == .firecracker,
            dependencyObservations: (cephCapable
                ? [
                    NodeDependencyObservation(
                        id: .cephClient, role: .storage, desiredState: .required,
                        ownership: .observeOnly, supervisorState: .notApplicable,
                        compatibility: .compatible, functionalState: .healthy,
                        checkedAt: now, affectedCapabilities: [.cephVolumes])
                ] : [])
                + (hypervisorType == .qemu
                    ? [
                        NodeDependencyObservation(
                            id: .libvirt, role: .compute, desiredState: .required,
                            ownership: .observeOnly, supervisorState: .notApplicable,
                            compatibility: .compatible, functionalState: .healthy,
                            checkedAt: now, affectedCapabilities: [.qemuPlacement])
                    ] : [])
                + (hypervisorType == .firecracker || overlayNetworking
                    ? [
                        NodeDependencyObservation(
                            id: .ovnOvs, role: .networking, desiredState: .required,
                            ownership: .observeOnly, supervisorState: .active,
                            compatibility: .compatible, functionalState: .healthy,
                            checkedAt: now, affectedCapabilities: [.overlayNetworking])
                    ] : []))
        return try await fixture.app.agentService.registerAgent(
            message, agentName: name,
            siteID: try fixture.site.requireID(),
            organizationScope: .organization(try fixture.organization.requireID())
        ).uuidString
    }

    private func report(
        agentId: String, volumes: [ObservedVolumeState]?,
        confirmedAbsences: [ConfirmedWorkloadAbsence]? = nil
    ) -> ObservedStateReport {
        ObservedStateReport(
            agentId: agentId, vms: [],
            resources: AgentResources(
                totalCPU: 16, availableCPU: 16,
                totalMemory: 1 << 34, availableMemory: 1 << 34,
                totalDisk: 1 << 40, availableDisk: 1 << 40),
            volumes: volumes, confirmedAbsences: confirmedAbsences)
    }

    // MARK: - Placement and names

    @Test("A never-placed Ceph disk can be deleted without an online client")
    func deleteUnplacedCeph() async throws {
        try await withFixture { fixture in
            try await registerCluster(fixture)
            let pool = try #require(await configureAccess(fixture).storagePool.id)
            let volume = try await fixture.builder.createVolume(
                name: "waiting", project: fixture.project, format: .raw, status: .creating,
                generation: 1, poolID: pool, createdBy: fixture.user)
            let id = try volume.requireID()
            let assigned = try await fixture.builder.createVolume(
                name: "assigned", project: fixture.project, format: .raw, status: .creating,
                generation: 1, poolID: pool, createdBy: fixture.user)
            assigned.reconcilerAgentId = UUID().uuidString
            try await assigned.save(on: fixture.app.db)
            try await fixture.app.test(.DELETE, "/api/volumes/\(try assigned.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .conflict)
            }
            try await fixture.app.test(.DELETE, "/api/volumes/\(id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .accepted)
            }
            for _ in 0..<100 {
                if try await Volume.find(id, on: fixture.app.db) == nil { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("Never-placed volume was not reaped")
        }
    }

    @Test("Maintenance recovers missed Ceph placement without claiming a boot disk or a deletion")
    func recoverUnplacedCeph() async throws {
        try await withFixture { fixture in
            try await registerCluster(fixture)
            let pool = try #require(await configureAccess(fixture).storagePool.id)
            let waiting = try await fixture.builder.createVolume(
                name: "waiting", project: fixture.project, format: .raw, status: .creating,
                generation: 1, poolID: pool, createdBy: fixture.user)
            let now = try await ClusterClock.read(on: fixture.app.db)
            waiting.convergenceDeadline = now.date.addingTimeInterval(900)
            try await waiting.save(on: fixture.app.db)
            let vm = try await fixture.builder.createVM(name: "waiting-vm", project: fixture.project)
            let boot = try await fixture.builder.createVolume(
                name: "boot", project: fixture.project, format: .raw, volumeType: .boot,
                status: .creating, generation: 1, poolID: pool, vmID: vm.id, deviceName: "disk0",
                bootOrder: 0, createdBy: fixture.user)
            let deleting = try await fixture.builder.createVolume(
                name: "deleting", project: fixture.project, format: .raw, status: .creating,
                desiredStatus: .absent, generation: 2, poolID: pool, createdBy: fixture.user)
            let storagePool = try #require(try await StoragePool.find(pool, on: fixture.app.db))
            try await VolumeService.placeCephVolume(
                volumeID: waiting.requireID(), generation: 1, sourceImageID: nil, requiresIOLimits: false,
                pool: storagePool, agents: [], at: now, on: fixture.app.db, app: fixture.app)
            let pending = try #require(try await Volume.find(waiting.id, on: fixture.app.db))
            #expect(pending.errorMessage == VolumeService.waitingForCephClient)
            #expect(pending.failedGeneration == nil)
            let agent = try await registerCephAgent(fixture, name: "late-client")
            let claimed = try await VolumeService.assignInitialCephReconciler(
                volumeID: waiting.requireID(), expectedGeneration: 1,
                agentID: UUID().uuidString, on: fixture.app.db)
            #expect(!claimed)
            await fixture.app.agentMaintenance.sweepUnplacedCephVolumes()
            let db = fixture.app.db
            #expect(try await Volume.find(waiting.id, on: db)?.reconcilerAgentId == agent)
            #expect(try await Volume.find(waiting.id, on: db)?.errorMessage == nil)
            #expect(try await Volume.find(boot.id, on: db)?.reconcilerAgentId == nil)
            #expect(try await Volume.find(deleting.id, on: db)?.reconcilerAgentId == nil)
        }
    }

    @Test("A create that never found a Ceph client times out with its placement reason")
    func unplacedCephTimeout() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            try await registerCluster(fixture)
            let pool = try #require(await configureAccess(fixture).storagePool.id)
            let volume = try await fixture.builder.createVolume(
                name: "waiting", project: fixture.project, format: .raw, status: .creating,
                generation: 1, poolID: pool, createdBy: fixture.user)
            let now = try await ClusterClock.read(on: db)
            volume.convergenceDeadline = now.date.addingTimeInterval(-1)
            volume.errorMessage = VolumeService.waitingForCephClient
            try await volume.save(on: db)
            await fixture.app.agentMaintenance.sweepStuckConvergence(at: now)
            let expired = try #require(try await Volume.find(volume.id, on: db))
            #expect(expired.failedGeneration == 1)
            #expect(expired.errorMessage?.contains("Ceph client") == true)
            #expect(expired.errorMessage?.contains("Timed out") == true)
        }
    }

    @Test("Late Ceph placement cannot reopen an expired or failed create", arguments: [false, true])
    func expiredCephPlacement(settled: Bool) async throws {
        try await withFixture { fixture in
            try await registerCluster(fixture)
            let pool = try #require(await configureAccess(fixture).storagePool.id)
            let db = fixture.app.db
            let volume = try await fixture.builder.createVolume(
                name: "expired", project: fixture.project, format: .raw, status: .creating,
                generation: 1, poolID: pool, createdBy: fixture.user)
            let id = try volume.requireID()
            let now = try await ClusterClock.read(on: db)
            volume.convergenceDeadline = now.date.addingTimeInterval(-1)
            try await volume.save(on: db)
            if settled {
                try await ResourceConvergence.recordExpiredDeadline(
                    volume, mutation: .create, at: now, timeoutReason: "Create timed out", on: db)
                #expect(try await Volume.find(id, on: db)?.failedGeneration == 1)
            }
            let agent = try await registerCephAgent(fixture, name: "late-client")
            await fixture.app.agentMaintenance.sweepUnplacedCephVolumes()
            #expect(try await Volume.find(id, on: db)?.reconcilerAgentId == nil)
            // A dispatch that read its candidate before the timeout must also lose.
            #expect(
                try await !VolumeService.assignInitialCephReconciler(
                    volumeID: id, expectedGeneration: 1, agentID: agent, on: db))
        }
    }

    @Test("Volume names conflict on clone and rename")
    func duplicateVolumeNames() async throws {
        try await withFixture { fixture in
            try await registerCluster(fixture)
            let pool = try #require(await configureAccess(fixture).storagePool.id)
            let agent = try await registerCephAgent(fixture, name: "volume-owner")
            let source = try await fixture.builder.createVolume(
                name: "original", project: fixture.project, format: .raw, generation: 1,
                observedGeneration: 1, poolID: pool, createdBy: fixture.user)
            source.reconcilerAgentId = agent
            try await source.save(on: fixture.app.db)
            _ = try await fixture.builder.createVolume(
                name: "taken", project: fixture.project, format: .raw, poolID: pool, createdBy: fixture.user)
            let path = "/api/volumes/\(try source.requireID())"
            try await fixture.app.test(.PUT, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(UpdateVolumeRequest(name: "taken", description: nil))
            } afterResponse: { response in
                #expect(response.status == .conflict)
            }
            try await fixture.app.test(.POST, "\(path)/clone") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(CloneVolumeRequest(name: "taken", description: nil))
            } afterResponse: { response in
                #expect(response.status == .conflict)
            }
        }
    }

    // MARK: - Image bases (STR-160)

    /// A pool, an image and one agent that knows image bases.
    private func imageBaseFixture(
        _ fixture: Fixture, overlayNetworking: Bool = false
    ) async throws -> (poolID: UUID, image: Image, agentID: String) {
        try await registerCluster(fixture)
        let poolID = try #require(await configureAccess(fixture).storagePool.id)
        let image = try await fixture.builder.createImage(project: fixture.project, uploadedBy: fixture.user)
        let agentID = try await registerCephAgent(
            fixture, name: "image-agent", imageBases: true, overlayNetworking: overlayNetworking)
        return (poolID, image, agentID)
    }

    /// Creates a volume from the image and waits until an agent has it.
    private func createImageVolume(_ fixture: Fixture, name: String, image: Image, poolID: UUID) async throws -> UUID {
        var created: UUID?
        try await fixture.app.test(.POST, "/api/volumes") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            try req.content.encode(
                CreateVolumeRequest(
                    name: name, description: "", projectId: try fixture.project.requireID(), environment: nil,
                    sizeGB: 10, format: nil, volumeType: "data", sourceImageId: try image.requireID(),
                    iopsTotal: nil, bpsTotal: nil, poolId: poolID))
        } afterResponse: { response in
            #expect(response.status == .accepted)
            created = try response.content.decode(AcceptedMutation<VolumeResponse>.self).resource.id
        }
        let volumeID = try #require(created)
        for _ in 0..<200 {
            if try await Volume.find(volumeID, on: fixture.app.db)?.reconcilerAgentId != nil { return volumeID }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("Volume \(name) was not placed")
        return volumeID
    }

    private func importsImage(_ volume: DesiredVolumeState) -> Bool {
        volume.source.hasImageInfo
    }

    private func onlyImageBase(_ fixture: Fixture) async throws -> CephImageBase {
        let bases = try await CephImageBase.query(on: fixture.app.db).all()
        #expect(bases.count == 1)
        return try #require(bases.first)
    }

    private func desiredVolume(_ fixture: Fixture, _ id: UUID, agentID: String) async throws -> DesiredVolumeState? {
        try await fixture.app.desiredStateAssembler.assemble(agentId: agentID)
            .volumes.values.first { $0.volumeID == id.uuidString }
    }

    @Test("Volumes made from one image in a Ceph pool share one stored copy of it")
    func volumesShareImageBase() async throws {
        try await withFixture { fixture in
            let (poolID, image, agentID) = try await imageBaseFixture(fixture)
            let first = try await createImageVolume(fixture, name: "first", image: image, poolID: poolID)
            let second = try await createImageVolume(fixture, name: "second", image: image, poolID: poolID)

            let base = try await onlyImageBase(fixture)
            let baseID = try base.requireID()
            #expect(base.agentId == agentID)
            #expect(!base.ready)

            let desiredBase = try #require(await desiredVolume(fixture, baseID, agentID: agentID))
            #expect(desiredBase.desiredStatus == .present)
            #expect(importsImage(desiredBase))
            #expect(!desiredBase.source.hasImageBaseVolumeID)
            guard case .ceph(let storage) = desiredBase.storage.value else {
                Issue.record("The image base was not assembled as Ceph storage")
                return
            }
            #expect(storage.configuration.namespace == "project-a")
            for volumeID in [first, second] {
                let desired = try #require(await desiredVolume(fixture, volumeID, agentID: agentID))
                #expect(desired.source.imageBaseVolumeID == baseID.uuidString)
                #expect(!desired.source.imageBaseReady)
            }

            // Users see only the volumes they made.
            try await fixture.app.test(.GET, "/api/volumes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .ok)
                #expect(!response.body.string.contains(baseID.uuidString))
            }

            // An unchanged payload answers an agent's poll with 304, so the
            // finished import has to change it for the volumes that wait.
            let assembler = fixture.app.desiredStateAssembler
            let waiting = try DesiredStateDigest.digest(of: await assembler.assemble(agentId: agentID))
            #expect(try DesiredStateDigest.digest(of: await assembler.assemble(agentId: agentID)) == waiting)
            _ = try await fixture.app.observedStateApplier.apply(
                report(
                    agentId: agentID,
                    volumes: [ObservedVolumeState(volumeId: baseID, present: true, observedGeneration: 1)]))
            #expect(try await onlyImageBase(fixture).ready)
            #expect(try DesiredStateDigest.digest(of: await assembler.assemble(agentId: agentID)) != waiting)
            let desired = try #require(await desiredVolume(fixture, first, agentID: agentID))
            #expect(desired.source.imageBaseReady)
        }
    }

    @Test("Image bases are requested and reported with a single database connection")
    func imageBaseWithOneConnection() async throws {
        try await withFixture { fixture in
            // The second application below has to read the Ceph keyring too.
            let key = SymmetricKey(size: .bits256)
            fixture.app.secretsEncryption = SecretsEncryptionService(key: key)
            let (poolID, image, agentID) = try await imageBaseFixture(fixture, overlayNetworking: true)
            let vm = try await fixture.builder.createVM(name: "clone-vm", project: fixture.project)
            let network = try await fixture.builder.createNetwork(
                name: "clone-net", project: fixture.project, site: fixture.site)
            _ = try await fixture.builder.attachNIC(to: vm, network: network, macAddress: "02:00:00:00:00:60")
            let boot = Volume(
                name: "clone-boot", description: "", projectID: try fixture.project.requireID(),
                environment: "default", size: 10 << 30, format: .raw, volumeType: .boot,
                createdByID: try fixture.user.requireID(), poolID: poolID, sourceImageID: try image.requireID())
            boot.$vm.id = try vm.requireID()
            boot.deviceName = VolumeDeviceName.disk(0).rawValue
            boot.bootOrder = 0
            boot.generation = 1
            try await boot.save(on: fixture.app.db)

            // A second connection would never come, and doorbells swallow that
            // error after the wait. So the time shows whether one was asked for.
            let poolTimeout = Duration.seconds(5)
            let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
            let single = try await Application.make(.testing, .shared(group))
            let database = try #require(fixture.app.storage[TestDatabaseNameKey.self])
            single.databases.use(
                .postgres(
                    configuration: PostgresTestDatabases.configuration(database: database),
                    maxConnectionsPerEventLoop: 1, connectionPoolTimeout: .seconds(5)),
                as: .psql)
            do {
                var environment = ProcessInfo.processInfo.environment
                environment["STRATO_SECRET_ENCRYPTION_KEY"] =
                    key.withUnsafeBytes { Data($0) }.base64EncodedString()
                try await configure(single, environmentVariables: environment)
                let agent = try #require(await Agent.find(UUID(uuidString: agentID), on: single.db))
                await single.coordination.recordAgentPresence(agentKey: agent.identity.key)
                let sameVM = try #require(await VM.find(vm.requireID(), on: single.db))
                let clock = ContinuousClock()
                let placement = try await clock.measure {
                    try await single.workloadPlacement.createVM(vm: sameVM, db: single.db)
                }
                #expect(placement < poolTimeout)
                #expect(sameVM.hypervisorId == agentID)
                let baseID = try await onlyImageBase(fixture).requireID()

                let ready = report(
                    agentId: agentID,
                    volumes: [ObservedVolumeState(volumeId: baseID, present: true, observedGeneration: 1)])
                let started = clock.now
                let outcome = try await AdvisoryLock.withSessionLock(
                    .object(.vmPlacement, id: UUID()), on: single.db, timeout: .seconds(5),
                    pollInterval: .milliseconds(25), logger: single.logger
                ) { pinned in
                    try await single.observedStateApplier.apply(
                        ready, at: try await ClusterClock.read(on: pinned), on: pinned)
                }
                #expect(clock.now - started < poolTimeout)
                #expect(outcome.peersToSync == [agentID])
            } catch {
                try? await single.asyncShutdown()
                try? await group.shutdownGracefully()
                throw error
            }
            try await single.asyncShutdown()
            try await group.shutdownGracefully()
        }
    }

    @Test("Volumes import the image themselves when the Ceph pool can't have a stored copy")
    func imageBaseFallsBackToImport() async throws {
        try await withFixture { fixture in
            let (poolID, image, agentID) = try await imageBaseFixture(fixture)
            let first = try await createImageVolume(fixture, name: "first", image: image, poolID: poolID)
            let baseID = try await onlyImageBase(fixture).requireID()
            _ = try await fixture.app.observedStateApplier.apply(
                report(
                    agentId: agentID,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: baseID, present: false, observedGeneration: 0,
                            lastError: "checksum mismatch", failedGeneration: 1)
                    ]))
            #expect(try await onlyImageBase(fixture).lastError == "checksum mismatch")
            let desired = try #require(await desiredVolume(fixture, first, agentID: agentID))
            #expect(importsImage(desired))
            #expect(!desired.source.hasImageBaseVolumeID)

            // The next volume gives the stored copy another try.
            let second = try await createImageVolume(fixture, name: "second", image: image, poolID: poolID)
            let retried = try await onlyImageBase(fixture)
            #expect(retried.id == baseID)
            #expect(retried.generation == 2)
            #expect(retried.lastError == nil)
            let desiredSecond = try #require(await desiredVolume(fixture, second, agentID: agentID))
            #expect(desiredSecond.source.imageBaseVolumeID == baseID.uuidString)
        }
    }

    @Test("Agents from before stored images import the image for each volume")
    func olderAgentsHaveNoImageBase() async throws {
        try await withFixture { fixture in
            try await registerCluster(fixture)
            let poolID = try #require(await configureAccess(fixture).storagePool.id)
            let image = try await fixture.builder.createImage(project: fixture.project, uploadedBy: fixture.user)
            let agentID = try await registerCephAgent(fixture, name: "older-agent")
            let volumeID = try await createImageVolume(fixture, name: "first", image: image, poolID: poolID)
            #expect(try await CephImageBase.query(on: fixture.app.db).count() == 0)
            let desired = try #require(await desiredVolume(fixture, volumeID, agentID: agentID))
            #expect(importsImage(desired))
            #expect(!desired.source.hasImageBaseVolumeID)
        }
    }

    @Test("Ceph cannot import an artifact incompatible with its image architecture")
    func incompatibleArtifact() async throws {
        try await withFixture { fixture in
            let (poolID, image, agentID) = try await imageBaseFixture(fixture)
            let id = try await createImageVolume(fixture, name: "original", image: image, poolID: poolID)
            let artifact = try #require(
                await ImageArtifact.query(on: fixture.app.db)
                    .filter(\.$image.$id == image.requireID()).first())
            artifact.architecture = image.architecture == .arm64 ? .x86_64 : .arm64
            try await artifact.save(on: fixture.app.db)
            let entry = try #require(await desiredVolume(fixture, id, agentID: agentID))
            #expect(!importsImage(entry))
            #expect(entry.source.kind == DesiredVolumeSource.clone)
        }
    }

    @Test("A replacement disk artifact cannot supply bytes for an earlier create")
    func replacedImageArtifact() async throws {
        try await withFixture { fixture in
            let (poolID, image, agentID) = try await imageBaseFixture(fixture)
            let volumeID = try await createImageVolume(fixture, name: "original", image: image, poolID: poolID)
            let imageID = try image.requireID()
            let replacement = ImageArtifact(
                imageID: imageID, kind: .diskImage, format: .qcow2, architecture: image.architecture,
                filename: "replacement.qcow2", size: 1 << 20, virtualSize: 1 << 20,
                checksum: String(repeating: "a", count: 64), storagePath: "replacement.qcow2")
            _ = try await ImageController.replaceArtifact(
                imageID: imageID, kind: .diskImage, with: replacement, on: fixture.app.db)
            let entry = try #require(await desiredVolume(fixture, volumeID, agentID: agentID))
            #expect(entry.hasSource)
            #expect(entry.source.kind == DesiredVolumeSource.clone)
            #expect(!entry.source.hasSourceVolumeID)
            #expect(!entry.source.hasSnapshotExportID)
        }
    }

    @Test("Deleting an image removes its stored copy once the agent confirms that")
    func imageDeletionRemovesImageBase() async throws {
        try await withFixture { fixture in
            let (poolID, image, agentID) = try await imageBaseFixture(fixture)
            _ = try await createImageVolume(fixture, name: "first", image: image, poolID: poolID)
            let baseID = try await onlyImageBase(fixture).requireID()

            let imagePath = "/api/projects/\(try fixture.project.requireID())/images/\(try image.requireID())"
            try await fixture.app.test(.DELETE, imagePath) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .noContent)
            }
            let removing = try await onlyImageBase(fixture)
            #expect(removing.desiredStatus == .absent)
            #expect(removing.generation == 2)
            let desired = try #require(await desiredVolume(fixture, baseID, agentID: agentID))
            #expect(desired.desiredStatus == .absent)
            #expect(!desired.hasSource)

            // A report from before the agent read the request names neither.
            _ = try await fixture.app.observedStateApplier.apply(report(agentId: agentID, volumes: []))
            _ = try await fixture.app.observedStateApplier.apply(
                report(
                    agentId: agentID, volumes: [],
                    confirmedAbsences: [.init(kind: .volume, workloadId: baseID, generation: 1)]))
            #expect(try await CephImageBase.query(on: fixture.app.db).count() == 1)

            _ = try await fixture.app.observedStateApplier.apply(
                report(
                    agentId: agentID, volumes: [],
                    confirmedAbsences: [.init(kind: .volume, workloadId: baseID, generation: 2)]))
            #expect(try await CephImageBase.query(on: fixture.app.db).count() == 0)
        }
    }

    @Test("An unfinished stored image moves to another agent, or volumes stop waiting for it")
    func unfinishedImageBaseLeavesOfflineAgent() async throws {
        try await withFixture { fixture in
            let (poolID, image, agentID) = try await imageBaseFixture(fixture)
            let volumeID = try await createImageVolume(fixture, name: "first", image: image, poolID: poolID)
            let service = CephImageBaseService(app: fixture.app)
            await service.sweep()
            #expect(try await onlyImageBase(fixture).agentId == agentID)

            let agent = try #require(await Agent.find(UUID(uuidString: agentID), on: fixture.app.db))
            agent.status = .offline
            try await agent.save(on: fixture.app.db)
            await service.sweep()
            #expect(try await onlyImageBase(fixture).agentId == nil)
            let desired = try #require(await desiredVolume(fixture, volumeID, agentID: agentID))
            #expect(importsImage(desired))
            #expect(!desired.source.hasImageBaseVolumeID)

            let other = try await registerCephAgent(fixture, name: "second-image-agent", imageBases: true)
            await service.sweep()
            #expect(try await onlyImageBase(fixture).agentId == other)
        }
    }

    @Test(
        "A project leaves a Ceph pool only after its stored images are removed, or can't be",
        arguments: [true, false])
    func accessDeletionRemovesImageBases(agentReportsFailure: Bool) async throws {
        try await withFixture { fixture in
            let (poolID, image, agentID) = try await imageBaseFixture(fixture)
            let volumeID = try await createImageVolume(fixture, name: "first", image: image, poolID: poolID)
            let baseID = try await onlyImageBase(fixture).requireID()
            func deleteAccess() async throws -> HTTPStatus {
                var status = HTTPStatus.ok
                try await fixture.app.test(.DELETE, "\(try accessPath(fixture))?cephxRevoked=true") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                } afterResponse: {
                    status = $0.status
                }
                return status
            }

            // With a volume there, the refusal leaves the stored image alone.
            #expect(try await deleteAccess() == .conflict)
            #expect(try await onlyImageBase(fixture).desiredStatus == .present)

            try await #require(await Volume.find(volumeID, on: fixture.app.db)).delete(on: fixture.app.db)
            #expect(try await deleteAccess() == .conflict)
            #expect(try await onlyImageBase(fixture).desiredStatus == .absent)

            // The key is already revoked, so the agent can't remove it. It may
            // not even be able to look, and then it reports nothing.
            if agentReportsFailure {
                _ = try await fixture.app.observedStateApplier.apply(
                    report(
                        agentId: agentID,
                        volumes: [
                            ObservedVolumeState(
                                volumeId: baseID, present: true, observedGeneration: 1,
                                lastError: "Operation not permitted", failedGeneration: 2)
                        ]))
            } else {
                let base = try await onlyImageBase(fixture)
                let requestedAt = try #require(base.removalRequestedAt)
                base.removalRequestedAt = requestedAt - CephImageBaseService.removalTimeLimit
                try await base.save(on: fixture.app.db)
            }
            #expect(try await deleteAccess() == .noContent)
            #expect(try await CephImageBase.query(on: fixture.app.db).count() == 0)
        }
    }

    // MARK: - Copies of volumes in use (STR-12)

    @Test("A Ceph volume is snapshotted and cloned while its VM runs", arguments: [true, false])
    func copiesVolumeOfRunningVM(agentClonesLive: Bool) async throws {
        try await withFixture { fixture in
            try await registerCluster(fixture)
            let poolID = try #require(await configureAccess(fixture).storagePool.id)
            let agentID = try await registerCephAgent(fixture, name: "live-copies", liveClones: agentClonesLive)
            let vm = try await fixture.builder.createVM(name: "database", project: fixture.project)
            vm.hypervisorId = agentID
            vm.status = .running
            vm.desiredStatus = .running
            try await vm.save(on: fixture.app.db)
            let volume = Volume(
                name: "data", description: "", projectID: try fixture.project.requireID(), environment: "default",
                size: 1 << 30, format: .raw, volumeType: .data, status: .attached,
                createdByID: try fixture.user.requireID(), poolID: poolID)
            volume.$vm.id = try vm.requireID()
            volume.deviceName = "vdb"
            volume.reconcilerAgentId = agentID
            volume.generation = 1
            volume.observedGeneration = 1
            try await volume.save(on: fixture.app.db)
            let path = "/api/volumes/\(try volume.requireID())"

            try await fixture.app.test(.GET, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                let volume = try response.content.decode(VolumeResponse.self)
                #expect(volume.poolMode == .ceph)
            }
            try await fixture.app.test(.POST, "\(path)/snapshot") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(CreateSnapshotRequest(name: "live", description: nil, ttlSeconds: nil))
            } afterResponse: { response in
                #expect(response.status == .accepted)
            }
            // Older agents refuse a capture that names a running VM, so it names none.
            let desired = try await fixture.app.desiredStateAssembler.assemble(agentId: agentID)
            let snapshot = try #require(desired.snapshots.values.first)
            #expect(desired.snapshots.values.count == 1)
            #expect(!snapshot.capture.hasAttachedVmID)
            #expect(!snapshot.capture.liveBackup)

            try await fixture.app.test(.POST, "\(path)/clone") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(CloneVolumeRequest(name: "copy", description: nil))
            } afterResponse: { response in
                #expect(response.status == (agentClonesLive ? .accepted : .conflict))
            }
            let copies = try await Volume.query(on: fixture.app.db).filter(\.$name == "copy").all()
            #expect(copies.count == (agentClonesLive ? 1 : 0))
            for copy in copies {
                copy.status = .available
                try await copy.save(on: fixture.app.db)
            }

            // Unlike the copies, a restore replaces what the VM would be reading.
            let taken = try #require(await VolumeSnapshot.query(on: fixture.app.db).first())
            #expect(SnapshotResponse(from: taken).consistency == nil)
            taken.applyCapturedFacts(ObservedSnapshotFacts(sizeBytes: nil, storagePath: "rbd://pool/disk@snapshot"))
            #expect(SnapshotResponse(from: taken).consistency == "crashConsistent")
            taken.status = .available
            try await taken.save(on: fixture.app.db)
            for status in [HTTPStatus.conflict, .accepted] {
                try await fixture.app.test(
                    .POST, "\(path)/snapshots/\(try taken.requireID())/restore"
                ) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                } afterResponse: { response in
                    #expect(response.status == status)
                }
                vm.status = .shutdown
                vm.desiredStatus = .shutdown
                try await vm.save(on: fixture.app.db)
            }
            let restored = try await fixture.app.desiredStateAssembler.assemble(agentId: agentID)
                .volumes.values.first { $0.volumeID == (try? volume.requireID().uuidString) }
            #expect(restored?.restore.snapshotID == (try taken.requireID().uuidString))
        }
    }

    @Test("Ceph credentials are encrypted, atomically rotated, and redacted from reads")
    func credentialsAreEncryptedAndRedacted() async throws {
        try await withFixture { fixture in
            let response = try await registerCluster(fixture)
            #expect(response.managed == false)
            #expect(response.hasCredential)
            #expect(response.monEndpoints == ["v2:mon-a.example:3300", "v2:[2001:db8::10]:3300"])

            let clusterID = try #require(response.id)
            let cluster = try #require(await CephCluster.find(clusterID, on: fixture.app.db))
            let observerSecretID = try #require(cluster.$keyringSecret.id)
            let observerSecret = try #require(
                await StoredSecret.find(observerSecretID, on: fixture.app.db))
            #expect(observerSecret.encryptedValue.hasPrefix(SecretsEncryptionService.encryptedPrefix))
            #expect(try fixture.encryption.decrypt(observerSecret.encryptedValue).contains("observer-secret"))

            try await fixture.app.test(.GET, try clusterPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { read in
                #expect(read.status == .ok)
                #expect(!read.body.string.contains("observer-secret"))
                #expect(!read.body.string.contains(observerSecretID.uuidString))
            }

            try await fixture.app.test(.PUT, try clusterPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    UpdateExternalCephClusterRequest(
                        monEndpoints: ["v2:mon-b.example:3300"],
                        clientName: "client.strato-observer",
                        keyring: "[client.strato-observer]\nkey = rotated-observer\n"))
            } afterResponse: { update in
                #expect(update.status == .ok)
                #expect(!update.body.string.contains("rotated-observer"))
            }
            let rotatedObserver = try #require(
                await StoredSecret.find(observerSecretID, on: fixture.app.db))
            #expect(try fixture.encryption.decrypt(rotatedObserver.encryptedValue).contains("rotated-observer"))

            let access = try await configureAccess(fixture)
            #expect(access.hasCredential)
            let accessID = try #require(access.id)
            let storedAccess = try #require(
                await CephProjectAccess.find(accessID, on: fixture.app.db))
            let projectSecretID = storedAccess.$keyringSecret.id
            let projectSecret = try #require(
                await StoredSecret.find(projectSecretID, on: fixture.app.db))
            #expect(projectSecret.encryptedValue.hasPrefix(SecretsEncryptionService.encryptedPrefix))
            #expect(try fixture.encryption.decrypt(projectSecret.encryptedValue).contains("project-secret"))

            fixture.app.secretsEncryption = .disabled
            try await fixture.app.test(.PUT, try accessPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    UpsertCephProjectAccessRequest(
                        clientName: "client.project-a",
                        keyring: """
                            [client.project-a]
                            key = plaintext-must-not-be-stored
                            caps mon = "profile rbd"
                            caps mgr = "profile rbd pool=rbd namespace=project-a"
                            caps osd = "profile rbd pool=rbd namespace=project-a"
                            """,
                        storagePoolName: "project-a-rbd", cephPoolName: "rbd",
                        namespace: "project-a"))
            } afterResponse: { rejected in
                #expect(rejected.status == .serviceUnavailable)
            }
            fixture.app.secretsEncryption = fixture.encryption
            let unrotatedProjectSecret = try #require(
                await StoredSecret.find(projectSecretID, on: fixture.app.db))
            #expect(
                try fixture.encryption.decrypt(unrotatedProjectSecret.encryptedValue)
                    .contains("project-secret"))

            // Metadata-only updates retain the exact credential indirection.
            let updated = try await configureAccess(
                fixture, keyring: nil, poolName: "project-a-rbd-renamed")
            #expect(updated.storagePool.name == "project-a-rbd-renamed")
            let reloadedAccess = try #require(
                await CephProjectAccess.find(accessID, on: fixture.app.db))
            #expect(reloadedAccess.$keyringSecret.id == projectSecretID)

            let rotatedProjectKeyring = """
                [client.project-a]
                key = rotated-project-secret
                caps mon = "profile rbd"
                caps mgr = "profile rbd pool=rbd namespace=project-a"
                caps osd = "profile rbd pool=rbd namespace=project-a"
                """
            try await fixture.app.test(.PUT, try accessPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    UpsertCephProjectAccessRequest(
                        clientName: "client.project-a", keyring: rotatedProjectKeyring,
                        storagePoolName: "project-a-rbd-renamed", cephPoolName: "rbd",
                        namespace: "project-a"))
            } afterResponse: { rejected in
                #expect(rejected.status == .badRequest)
                #expect(rejected.body.string.contains("cephxRevoked"))
            }
            #expect(try await CephCredentialRevocation.query(on: fixture.app.db).count() == 0)

            let agentID = try await registerCephAgent(fixture, name: "credential-cleanup-client")
            _ = try await configureAccess(
                fixture, keyring: rotatedProjectKeyring,
                poolName: "project-a-rbd-renamed", cephxRevoked: true)
            let rotatedAccess = try #require(
                await CephProjectAccess.find(accessID, on: fixture.app.db))
            let rotatedSecretID = rotatedAccess.$keyringSecret.id
            #expect(rotatedSecretID != projectSecretID)
            let removedProjectSecret = try await StoredSecret.find(
                projectSecretID, on: fixture.app.db)
            #expect(removedProjectSecret == nil)
            let rotatedSecret = try #require(
                await StoredSecret.find(rotatedSecretID, on: fixture.app.db))
            #expect(
                try fixture.encryption.decrypt(rotatedSecret.encryptedValue)
                    .contains("rotated-project-secret"))
            let revocation = try #require(
                await CephCredentialRevocation.query(on: fixture.app.db).first())
            #expect(revocation.clusterID == clusterID)
            #expect(revocation.credentialID == projectSecretID)
            let desired = try await fixture.app.desiredStateAssembler.assemble(agentId: agentID)
            #expect(
                desired.cephCredentialRevocations.values
                    == [
                        DesiredCephCredentialRevocation(
                            clusterId: clusterID, credentialId: projectSecretID)
                    ])

            try await fixture.app.test(.GET, try accessPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { read in
                #expect(read.status == .ok)
                #expect(!read.body.string.contains("project-secret"))
                #expect(!read.body.string.contains(projectSecretID.uuidString))
                #expect(!read.body.string.contains(rotatedSecretID.uuidString))
            }

            try await fixture.app.test(
                .GET, "/api/projects/\(try fixture.project.requireID())/storage-pools"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { listed in
                #expect(listed.status == .ok)
                let pools = try listed.content.decode([StoragePoolResponse].self)
                #expect(pools.map(\.mode) == [.local, .ceph])
            }
        }
    }

    @Test("Ceph access deletion requires upstream revocation and tombstones survive until site deletion")
    func credentialRevocationLifecycle() async throws {
        try await withFixture { fixture in
            let cluster = try await registerCluster(fixture)
            let access = try await configureAccess(fixture)
            let clusterID = try #require(cluster.id)
            let credentialID = try await runtimeCredentialID(access, fixture: fixture)

            try await fixture.app.test(.DELETE, try accessPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .badRequest)
                #expect(response.body.string.contains("cephxRevoked=true"))
            }
            let accessBeforeConfirmedRevocation = try await CephProjectAccess.find(
                access.id, on: fixture.app.db)
            let secretBeforeConfirmedRevocation = try await StoredSecret.find(
                credentialID, on: fixture.app.db)
            #expect(accessBeforeConfirmedRevocation != nil)
            #expect(secretBeforeConfirmedRevocation != nil)

            try await fixture.app.test(
                .DELETE, "\(try accessPath(fixture))?cephxRevoked=true"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .noContent)
            }
            let removedAccess = try await CephProjectAccess.find(access.id, on: fixture.app.db)
            let removedPool = try await StoragePool.find(
                access.storagePool.id, on: fixture.app.db)
            let removedCredential = try await StoredSecret.find(
                credentialID, on: fixture.app.db)
            #expect(removedAccess == nil)
            #expect(removedPool == nil)
            #expect(removedCredential == nil)
            let tombstone = try #require(
                await CephCredentialRevocation.query(on: fixture.app.db).first())
            #expect(tombstone.clusterID == clusterID)
            #expect(tombstone.credentialID == credentialID)

            try await fixture.app.test(.DELETE, try clusterPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .noContent)
            }
            #expect(try await CephCredentialRevocation.query(on: fixture.app.db).count() == 1)

            try await fixture.app.test(
                .DELETE, "/api/sites/\(try fixture.site.requireID())"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .noContent)
            }
            #expect(try await CephCredentialRevocation.query(on: fixture.app.db).count() == 0)
        }
    }

    @Test("Ceph input validation and tenant identities fail closed")
    func tenantValidationAndUniqueness() async throws {
        try await withFixture { fixture in
            fixture.app.secretsEncryption = .disabled
            try await fixture.app.test(.POST, try clusterPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    CreateExternalCephClusterRequest(
                        fsid: UUID().uuidString,
                        monEndpoints: ["v2:mon.example:3300"],
                        clientName: "client.observer",
                        keyring: "[client.observer]\nkey = plaintext-must-not-be-stored\n"))
            } afterResponse: { response in
                #expect(response.status == .serviceUnavailable)
                #expect(response.body.string.contains("STRATO_SECRET_ENCRYPTION_KEY"))
            }
            #expect(try await CephCluster.query(on: fixture.app.db).count() == 0)
            #expect(try await StoredSecret.query(on: fixture.app.db).count() == 0)
            fixture.app.secretsEncryption = fixture.encryption

            for endpoint in ["v2:<bad>:3300", "v2:[not-an-ipv6]:3300", "v2:[2001:db8::1]3300"] {
                try await fixture.app.test(.POST, try clusterPath(fixture)) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                    try req.content.encode(
                        CreateExternalCephClusterRequest(
                            fsid: UUID().uuidString, monEndpoints: [endpoint],
                            clientName: "client.observer",
                            keyring: "[client.observer]\nkey = secret\n"))
                } afterResponse: { response in
                    #expect(response.status == .badRequest)
                }
            }

            _ = try await registerCluster(fixture)

            for unsafeKeyring in [
                "[client.project-a]\nkey = missing-cap\n",
                """
                [client.project-a]
                key = broad-cap
                caps mon = "allow *"
                caps mgr = "profile rbd pool=rbd namespace=project-a"
                caps osd = "profile rbd pool=rbd namespace=project-a"
                """,
                """
                [client.project-a]
                key = multiple-caps
                caps mon = "profile rbd"
                caps mgr = "profile rbd pool=rbd namespace=project-a"
                caps osd = "profile rbd pool=rbd namespace=project-a"
                caps osd = "profile rbd pool=rbd namespace=another-project"
                """,
                """
                [client.project-a]
                key = extra-service-cap
                caps mon = "profile rbd"
                caps mgr = "profile rbd pool=rbd namespace=project-a"
                caps osd = "profile rbd pool=rbd namespace=project-a"
                caps mds = "allow *"
                """,
            ] {
                try await fixture.app.test(.PUT, try accessPath(fixture)) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                    try req.content.encode(
                        UpsertCephProjectAccessRequest(
                            clientName: "client.project-a", keyring: unsafeKeyring,
                            storagePoolName: "unsafe", cephPoolName: "rbd",
                            namespace: "project-a"))
                } afterResponse: { response in
                    #expect(response.status == .badRequest)
                }
            }

            _ = try await configureAccess(fixture)
            try await fixture.app.test(.PUT, try accessPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    UpsertCephProjectAccessRequest(
                        clientName: "client.project-a", keyring: nil,
                        storagePoolName: "project-a-rbd", cephPoolName: "rbd",
                        namespace: "project-a-moved"))
            } afterResponse: { response in
                #expect(response.status == .badRequest)
            }
            let otherProject = try await fixture.builder.createProject(
                name: "Other Ceph Project", description: "tenant B",
                organization: fixture.organization)

            for attempt in [
                ("client.project-a", "project-b"),
                ("client.strato-observer", "project-c"),
            ] {
                try await fixture.app.test(
                    .PUT, try accessPath(fixture, project: otherProject)
                ) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                    try req.content.encode(
                        UpsertCephProjectAccessRequest(
                            clientName: attempt.0,
                            keyring: """
                                [\(attempt.0)]
                                key = other-secret
                                caps mon = "profile rbd"
                                caps mgr = "profile rbd pool=rbd namespace=\(attempt.1)"
                                caps osd = "profile rbd pool=rbd namespace=\(attempt.1)"
                                """,
                            storagePoolName: "other-\(attempt.1)", cephPoolName: "rbd",
                            namespace: attempt.1))
                } afterResponse: { response in
                    #expect(response.status == .conflict)
                }
            }

            try await fixture.app.test(
                .PUT, try accessPath(fixture, project: otherProject)
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    UpsertCephProjectAccessRequest(
                        clientName: "client.project-b",
                        keyring: "[client.someone-else]\nkey = other-secret\n",
                        storagePoolName: "other", cephPoolName: "rbd", namespace: "project-b"))
            } afterResponse: { response in
                #expect(response.status == .badRequest)
            }

            try await fixture.app.test(
                .PUT, try accessPath(fixture, project: otherProject)
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    UpsertCephProjectAccessRequest(
                        clientName: "client.project-b",
                        keyring: """
                            [client.project-b]
                            key = other-secret
                            caps mon = "profile rbd"
                            caps mgr = "profile rbd pool=rbd namespace=project-a"
                            caps osd = "profile rbd pool=rbd namespace=project-a"
                            """,
                        storagePoolName: "other", cephPoolName: "rbd", namespace: "project-a"))
            } afterResponse: { response in
                #expect(response.status == .conflict)
            }

            // Failed validation and uniqueness checks must not strand secrets.
            #expect(try await StoredSecret.query(on: fixture.app.db).count() == 2)
        }
    }

    @Test("Projects with Ceph access cannot be transferred or deleted")
    func projectLifecycleIsGuarded() async throws {
        try await withFixture { fixture in
            _ = try await registerCluster(fixture)
            _ = try await configureAccess(fixture)
            let destination = try await fixture.builder.createOrganization(name: "Ceph Destination")

            try await fixture.app.test(
                .POST, "/api/projects/\(try fixture.project.requireID())/transfer"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    TransferProjectRequest(
                        organizationId: try destination.requireID(),
                        organizationalUnitId: nil))
            } afterResponse: { response in
                #expect(response.status == .conflict)
                #expect(response.body.string.contains("Ceph storage access"))
            }

            let retained = try #require(
                await Project.find(try fixture.project.requireID(), on: fixture.app.db))
            #expect(retained.$organization.id == fixture.organization.id)

            try await fixture.app.test(
                .DELETE, "/api/projects/\(try fixture.project.requireID())"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .conflict)
                #expect(response.body.string.contains("Ceph storage access"))
            }
            #expect(
                try await Project.find(try fixture.project.requireID(), on: fixture.app.db)
                    != nil)

            try await fixture.app.test(
                .DELETE, "/api/organizations/\(try fixture.organization.requireID())"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .conflict)
                #expect(response.body.string.contains("external Ceph storage access"))
                #expect(response.body.string.contains(fixture.project.name))
            }
        }
    }

    @Test("Firecracker Ceph boot placement uses a capable site client and no replica")
    func firecrackerCephBootVolume() async throws {
        try await withFixture { fixture in
            let cluster = try await registerCluster(fixture)
            let access = try await configureAccess(fixture)
            let poolID = try #require(access.storagePool.id)
            _ = try await fixture.builder.createNetwork(
                name: "ceph-vm-network", project: fixture.project, site: fixture.site)

            let image = Image(
                name: "firecracker-ceph-image", description: "kernel and rootfs",
                projectID: try fixture.project.requireID(), architecture: .arm64,
                status: .ready, uploadedByID: try fixture.user.requireID())
            try await image.save(on: fixture.app.db)
            let imageID = try image.requireID()
            let checksum = String(repeating: "c", count: 64)
            try await ImageArtifact(
                imageID: imageID, kind: .kernel, format: nil, architecture: .arm64,
                filename: "vmlinux", size: 1, checksum: checksum,
                storagePath: "images/\(imageID)/kernel/vmlinux"
            ).save(on: fixture.app.db)
            try await ImageArtifact(
                imageID: imageID, kind: .rootfs, format: .raw, architecture: .arm64,
                filename: "rootfs.raw", size: 1, virtualSize: 1, checksum: checksum,
                storagePath: "images/\(imageID)/rootfs/rootfs.raw"
            ).save(on: fixture.app.db)

            let incapable = try await registerCephAgent(
                fixture, name: "firecracker-no-ceph", hypervisorType: .firecracker,
                architecture: .arm64, cephCapable: false)
            let capable = try await registerCephAgent(
                fixture, name: "firecracker-ceph", hypervisorType: .firecracker,
                architecture: .arm64, availableDisk: 0)

            try await fixture.app.test(.POST, "/api/vms") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    CreateVMBody(
                        name: "firecracker-rbd", imageId: imageID,
                        projectId: try fixture.project.requireID(),
                        disk: 10 * 1024 * 1024 * 1024, poolId: poolID,
                        networkName: "ceph-vm-network", hypervisorType: .firecracker))
            } afterResponse: { response in
                #expect(response.status == .accepted)
            }

            var placedVM: VM?
            for _ in 0..<150 {
                placedVM = try await VM.query(on: fixture.app.db)
                    .filter(\.$name == "firecracker-rbd").first()
                if placedVM?.hypervisorId != nil || placedVM?.conditions.degraded != nil { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            let vm = try #require(placedVM)
            let vmID = try vm.requireID()
            #expect(vm.hypervisorId == capable)
            #expect(vm.hypervisorId != incapable)
            let reservation = await fixture.app.coordination.activeReservations(
                agentIds: [capable])[capable]
            #expect(reservation?.disk == 0)

            let boot = try #require(
                await Volume.query(on: fixture.app.db)
                    .filter(\.$vm.$id == vmID)
                    .filter(\.$volumeType == .boot)
                    .first())
            let bootID = try boot.requireID()
            #expect(boot.$pool.id == poolID)
            #expect(boot.format == .raw)
            #expect(boot.reconcilerAgentId == capable)
            #expect(
                try await VolumeReplica.query(on: fixture.app.db)
                    .filter(\.$volume.$id == bootID).count() == 0)

            let clusterID = try #require(cluster.id)
            let credentialID = try await runtimeCredentialID(access, fixture: fixture)
            let attachment = DiskAttachment.rbd(
                pool: "rbd", image: "strato-volume-\(bootID.uuidString.lowercased())",
                namespace: "project-a", user: "project-a",
                monEndpoints: cluster.monEndpoints,
                clusterId: clusterID, credentialId: credentialID,
                configPath:
                    "/var/lib/strato/ceph/\(clusterID.uuidString.lowercased())/\(credentialID.uuidString.lowercased())/ceph.conf"
            )
            _ = try await fixture.app.observedStateApplier.apply(
                report(
                    agentId: capable,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: bootID, present: true, attachment: attachment,
                            observedGeneration: boot.generation)
                    ]))

            let desired = try await fixture.app.desiredStateAssembler.assemble(agentId: capable)
            let desiredBoot = try #require(desired.volumes.values.first { $0.volumeID == bootID.uuidString })
            guard case .ceph(let storageValue) = desiredBoot.storage.value else {
                Issue.record("Firecracker boot volume was not assembled as Ceph storage")
                return
            }
            let storage = storageValue.configuration
            #expect(storage.clusterID == clusterID.uuidString)
            #expect(desiredBoot.attachment.vmID == vmID.uuidString)
            let desiredVM = try #require(desired.vms.values.first { $0.vmID == vmID.uuidString })
            #expect(desiredVM.spec.volumes.values.first?.attachment == attachment)
        }
    }

    @Test("Firecracker-only Ceph clients capture snapshots and reassign deletion")
    func firecrackerCephSnapshotLifecycle() async throws {
        try await withFixture { fixture in
            let cluster = try await registerCluster(fixture)
            let access = try await configureAccess(fixture)
            let poolID = try #require(access.storagePool.id)
            let clusterID = try #require(cluster.id)
            let credentialID = try await runtimeCredentialID(access, fixture: fixture)
            let original = try await registerCephAgent(
                fixture, name: "firecracker-rbd-original", hypervisorType: .firecracker,
                architecture: .arm64)

            var volumeID: UUID?
            try await fixture.app.test(.POST, "/api/volumes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    CreateVolumeRequest(
                        name: "firecracker-rbd-data", description: nil,
                        projectId: try fixture.project.requireID(), environment: nil,
                        sizeGB: 1, format: "raw", volumeType: "data", sourceImageId: nil,
                        iopsTotal: nil, bpsTotal: nil, poolId: poolID))
            } afterResponse: { response in
                #expect(response.status == .accepted)
                volumeID = try response.content.decode(
                    AcceptedMutation<VolumeResponse>.self
                ).resource.id
            }
            let id = try #require(volumeID)
            var placed: Volume?
            for _ in 0..<100 {
                placed = try await Volume.find(id, on: fixture.app.db)
                if placed?.reconcilerAgentId != nil { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            let volume = try #require(placed)
            #expect(volume.reconcilerAgentId == original)
            let attachment = DiskAttachment.rbd(
                pool: "rbd", image: CephVolumeStorage.imageName(volumeId: id),
                namespace: "project-a",
                user: "project-a", monEndpoints: cluster.monEndpoints,
                clusterId: clusterID, credentialId: credentialID,
                configPath:
                    "/var/lib/strato/ceph/\(clusterID.uuidString.lowercased())/\(credentialID.uuidString.lowercased())/ceph.conf"
            )
            _ = try await fixture.app.observedStateApplier.apply(
                report(
                    agentId: original,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: id, present: true, attachment: attachment,
                            observedGeneration: volume.generation)
                    ]))

            try await fixture.app.test(.POST, "/api/volumes/\(id)/snapshot") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    CreateSnapshotRequest(
                        name: "native-rbd", description: nil, ttlSeconds: nil))
            } afterResponse: { response in
                #expect(response.status == .accepted)
            }
            let snapshot = try #require(
                await VolumeSnapshot.query(on: fixture.app.db)
                    .filter(\.$volume.$id == id).first())
            #expect(snapshot.agentId == original)
            #expect(try await grantsOnSingleResources(on: fixture.app.db) == [])
            let expired = VolumeSnapshot(
                name: "expired-native-rbd", description: "retention reassignment",
                volumeID: id, projectID: try fixture.project.requireID(),
                environment: volume.environment, size: volume.size,
                agentId: original, expiresAt: Date().addingTimeInterval(-1),
                createdByID: try fixture.user.requireID())
            try await expired.save(on: fixture.app.db)

            guard let originalID = UUID(uuidString: original),
                let originalAgent = try await Agent.find(originalID, on: fixture.app.db)
            else { Issue.record("Missing original Firecracker Ceph client"); return }
            originalAgent.status = .offline
            originalAgent.lastHeartbeat = Date().addingTimeInterval(-120)
            try await originalAgent.save(on: fixture.app.db)
            let replacement = try await registerCephAgent(
                fixture, name: "firecracker-rbd-replacement", hypervisorType: .firecracker,
                architecture: .arm64)

            try await fixture.app.test(
                .DELETE, "/api/volumes/\(id)/snapshots/\(try snapshot.requireID())"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .accepted)
            }
            let terminating = try #require(
                await VolumeSnapshot.find(try snapshot.requireID(), on: fixture.app.db))
            #expect(terminating.desiredStatus == .absent)
            #expect(terminating.agentId == replacement)
            await SnapshotRetentionSweep.run(app: fixture.app)
            let expiredTerminating = try #require(
                await VolumeSnapshot.find(try expired.requireID(), on: fixture.app.db))
            #expect(expiredTerminating.desiredStatus == .absent)
            #expect(expiredTerminating.agentId == replacement)
            #expect(
                try await VolumeReplica.query(on: fixture.app.db)
                    .filter(\.$volume.$id == id).count() == 0)
        }
    }

    @Test("Ceph volume convergence has no replicas and moves only its reconciler between VM hosts")
    func cephVolumeLifecycleHasNoReplicas() async throws {
        try await withFixture { fixture in
            let clusterResponse = try await registerCluster(fixture)
            let accessResponse = try await configureAccess(fixture)
            let poolID = try #require(accessResponse.storagePool.id)
            let accessID = try #require(accessResponse.id)
            let credentialID = try await runtimeCredentialID(accessResponse, fixture: fixture)
            let clusterID = try #require(clusterResponse.id)
            let agentA = try await registerCephAgent(fixture, name: "ceph-agent-a")
            let agentB = try await registerCephAgent(fixture, name: "ceph-agent-b")

            var createdID: UUID?
            try await fixture.app.test(.POST, "/api/volumes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    CreateVolumeRequest(
                        name: "ceph-data", description: "shared RBD",
                        projectId: try fixture.project.requireID(), environment: nil,
                        sizeGB: 10, format: nil, volumeType: "data", sourceImageId: nil,
                        iopsTotal: nil, bpsTotal: nil, poolId: poolID))
            } afterResponse: { response in
                #expect(response.status == .accepted)
                let accepted = try response.content.decode(AcceptedMutation<VolumeResponse>.self)
                createdID = accepted.resource.id
                #expect(accepted.resource.format == .raw)
            }
            let volumeID = try #require(createdID)

            var volume: Volume?
            for _ in 0..<100 {
                volume = try await Volume.find(volumeID, on: fixture.app.db)
                if volume?.reconcilerAgentId != nil { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            let placed = try #require(volume)
            #expect(placed.reconcilerAgentId != nil)
            #expect(
                try await VolumeReplica.query(on: fixture.app.db)
                    .filter(\.$volume.$id == volumeID).count() == 0)

            // Make A the explicit execution owner for the mobility sequence.
            placed.reconcilerAgentId = agentA
            try await placed.save(on: fixture.app.db)

            // Exercise the actual producer/consumer contract: the assembler
            // must name the StoredSecret UUID (not the access-row UUID), and
            // the attachment echo derived from that desired storage must pass
            // observed-state validation unchanged.
            let initialDesired = try await fixture.app.desiredStateAssembler.assemble(
                agentId: agentA)
            let desiredVolume = try #require(
                initialDesired.volumes.values.first { $0.volumeID == volumeID.uuidString })
            guard case .ceph(let desiredStorageValue) = desiredVolume.storage.value else {
                Issue.record("Ceph volume was not assembled with Ceph storage")
                return
            }
            let desiredStorage = desiredStorageValue.configuration
            #expect(desiredStorage.credentialID == credentialID.uuidString)
            #expect(desiredStorage.credentialID != accessID.uuidString)

            // Presence without a valid canonical RBD attachment cannot settle
            // the create: there is nothing safe for a VM spec to consume yet.
            _ = try await fixture.app.observedStateApplier.apply(
                report(
                    agentId: agentA,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true, attachment: nil,
                            observedGeneration: 1)
                    ]))
            let attachmentless = try #require(await Volume.find(volumeID, on: fixture.app.db))
            #expect(attachmentless.status == .creating)
            #expect(attachmentless.diskAttachment == nil)
            #expect(!attachmentless.conditions.converged)

            // RBD/libvirt uses the cephx user without the `client.` prefix.
            let attachment = DiskAttachment.rbd(
                pool: desiredStorage.pool,
                image: CephVolumeStorage.imageName(volumeId: volumeID),
                namespace: desiredStorage.namespace,
                user: String(desiredStorage.clientName.dropFirst("client.".count)),
                monEndpoints: desiredStorage.monEndpoints.values,
                clusterId: try UUID(protocolString: desiredStorage.clusterID),
                credentialId: try UUID(protocolString: desiredStorage.credentialID),
                configPath:
                    "/var/lib/strato/ceph/\(desiredStorage.clusterID.lowercased())/\(desiredStorage.credentialID.lowercased())/ceph.conf"
            )
            let wrongVolumeAttachment = DiskAttachment.rbd(
                pool: desiredStorage.pool,
                image: CephVolumeStorage.imageName(
                    volumeId: UUID(uuidString: "99999999-8888-4777-8666-555555555555")!),
                namespace: desiredStorage.namespace,
                user: String(desiredStorage.clientName.dropFirst("client.".count)),
                monEndpoints: desiredStorage.monEndpoints.values,
                clusterId: try UUID(protocolString: desiredStorage.clusterID),
                credentialId: try UUID(protocolString: desiredStorage.credentialID),
                configPath:
                    "/var/lib/strato/ceph/\(desiredStorage.clusterID.lowercased())/\(desiredStorage.credentialID.lowercased())/ceph.conf"
            )
            await #expect(throws: Abort.self) {
                try await fixture.app.observedStateApplier.apply(
                    report(
                        agentId: agentA,
                        volumes: [
                            ObservedVolumeState(
                                volumeId: volumeID, present: true,
                                attachment: wrongVolumeAttachment,
                                observedGeneration: 1)
                        ]))
            }
            let rejected = try #require(await Volume.find(volumeID, on: fixture.app.db))
            #expect(rejected.diskAttachment == nil)

            _ = try await fixture.app.observedStateApplier.apply(
                report(
                    agentId: agentA,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true, attachment: attachment,
                            observedGeneration: 1)
                    ]))
            let settled = try #require(await Volume.find(volumeID, on: fixture.app.db))
            #expect(settled.status == .available)
            #expect(settled.diskAttachment == attachment)
            #expect(settled.conditions.converged)
            #expect(
                try await VolumeReplica.query(on: fixture.app.db)
                    .filter(\.$volume.$id == volumeID).count() == 0)

            try await fixture.app.test(.PUT, try accessPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    UpsertCephProjectAccessRequest(
                        clientName: "client.project-a-renamed",
                        keyring: """
                            [client.project-a-renamed]
                            key = replacement
                            caps mon = "profile rbd"
                            caps mgr = "profile rbd pool=rbd namespace=project-a"
                            caps osd = "profile rbd pool=rbd namespace=project-a"
                            """,
                        storagePoolName: accessResponse.storagePool.name,
                        cephPoolName: "rbd", namespace: "project-a"))
            } afterResponse: { response in
                #expect(response.status == .conflict)
            }
            let immutableAccess = try #require(
                await CephProjectAccess.find(accessID, on: fixture.app.db))
            #expect(immutableAccess.clientName == "client.project-a")

            try await fixture.app.test(.PUT, try accessPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    UpsertCephProjectAccessRequest(
                        clientName: "client.project-a",
                        keyring: """
                            [client.project-a]
                            key = rotated-after-use
                            caps mon = "profile rbd"
                            caps mgr = "profile rbd pool=rbd namespace=project-a"
                            caps osd = "profile rbd pool=rbd namespace=project-a"
                            """,
                        storagePoolName: accessResponse.storagePool.name,
                        cephPoolName: "rbd", namespace: "project-a",
                        cephxRevoked: true))
            } afterResponse: { response in
                #expect(response.status == .conflict)
            }
            try await fixture.app.test(.PUT, try clusterPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    UpdateExternalCephClusterRequest(
                        monEndpoints: ["v2:replacement-mon.example:3300"],
                        clientName: "client.strato-observer", keyring: nil))
            } afterResponse: { response in
                #expect(response.status == .conflict)
            }

            let unplacedVM = try await fixture.builder.createVM(
                name: "unplaced-vm", project: fixture.project)
            #expect(unplacedVM.hypervisorId == nil)
            try await fixture.app.test(.POST, "/api/volumes/\(volumeID)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    AttachVolumeRequest(
                        vmId: try unplacedVM.requireID(), deviceName: nil,
                        bootOrder: nil, readonly: nil))
            } afterResponse: { response in
                #expect(response.status == .conflict)
                #expect(response.body.string.contains("placed VM"))
            }

            let vmA = try await fixture.builder.createVM(name: "vm-a", project: fixture.project)
            vmA.hypervisorId = agentA
            try await vmA.save(on: fixture.app.db)
            let vmB = try await fixture.builder.createVM(name: "vm-b", project: fixture.project)
            vmB.hypervisorId = agentB
            try await vmB.save(on: fixture.app.db)

            func attach(to vm: VM) async throws {
                try await fixture.app.test(.POST, "/api/volumes/\(volumeID)/attach") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                    try req.content.encode(
                        AttachVolumeRequest(
                            vmId: try vm.requireID(), deviceName: nil,
                            bootOrder: nil, readonly: nil))
                } afterResponse: { response in
                    #expect(response.status == .accepted)
                }
            }
            func detach() async throws {
                try await fixture.app.test(.POST, "/api/volumes/\(volumeID)/detach") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                } afterResponse: { response in
                    #expect(response.status == .accepted)
                }
            }

            try await attach(to: vmA)
            var moved = try #require(await Volume.find(volumeID, on: fixture.app.db))
            #expect(moved.reconcilerAgentId == agentA)
            #expect(moved.diskAttachment == attachment)
            try await detach()
            moved = try #require(await Volume.find(volumeID, on: fixture.app.db))
            #expect(moved.reconcilerAgentId == agentA)

            try await fixture.app.test(.POST, "/api/volumes/\(volumeID)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    AttachVolumeRequest(
                        vmId: try vmB.requireID(), deviceName: nil,
                        bootOrder: nil, readonly: nil))
            } afterResponse: { response in
                #expect(response.status == .conflict)
                #expect(response.body.string.contains("previous Ceph detach"))
            }
            let detachGeneration = moved.generation

            guard let agentAID = UUID(uuidString: agentA),
                let detachingAgent = try await Agent.find(agentAID, on: fixture.app.db)
            else { Issue.record("Missing detaching Ceph agent A"); return }
            detachingAgent.status = .offline
            detachingAgent.lastHeartbeat = Date().addingTimeInterval(-120)
            try await detachingAgent.save(on: fixture.app.db)
            try await fixture.app.test(.DELETE, "/api/volumes/\(volumeID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .conflict)
            }
            let retainedForDetach = try #require(
                await Volume.find(volumeID, on: fixture.app.db))
            #expect(retainedForDetach.desiredStatus == .present)
            #expect(retainedForDetach.reconcilerAgentId == agentA)
            detachingAgent.status = .online
            detachingAgent.lastHeartbeat = Date()
            detachingAgent.dependencyObservationsReceivedAt = Date()
            try await detachingAgent.save(on: fixture.app.db)

            _ = try await fixture.app.observedStateApplier.apply(
                report(
                    agentId: agentA,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true, attachment: attachment,
                            attachedVMId: try vmA.requireID(),
                            observedGeneration: detachGeneration,
                            lastError: "detach refused", failedGeneration: detachGeneration)
                    ]))
            try await fixture.app.test(.POST, "/api/volumes/\(volumeID)/attach") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    AttachVolumeRequest(
                        vmId: try vmB.requireID(), deviceName: nil,
                        bootOrder: nil, readonly: nil))
            } afterResponse: { response in
                #expect(response.status == .conflict)
                #expect(response.body.string.contains("previous Ceph detach"))
            }
            _ = try await fixture.app.observedStateApplier.apply(
                report(
                    agentId: agentA,
                    volumes: [
                        ObservedVolumeState(
                            volumeId: volumeID, present: true, attachment: attachment,
                            attachedVMId: nil, observedGeneration: detachGeneration)
                    ]))

            try await attach(to: vmB)
            moved = try #require(await Volume.find(volumeID, on: fixture.app.db))
            #expect(moved.reconcilerAgentId == agentB)
            #expect(moved.diskAttachment == attachment)
            #expect(
                try await VolumeReplica.query(on: fixture.app.db)
                    .filter(\.$volume.$id == volumeID).count() == 0)

            try await detach()
            moved = try #require(await Volume.find(volumeID, on: fixture.app.db))
            moved.observedGeneration = moved.generation
            moved.status = .available
            try await moved.save(on: fixture.app.db)
            guard let agentBID = UUID(uuidString: agentB),
                let staleAgent = try await Agent.find(agentBID, on: fixture.app.db)
            else { Issue.record("Missing Ceph agent B"); return }
            staleAgent.dependencyObservationsReceivedAt =
                Date().addingTimeInterval(-Agent.dependencyObservationStaleAfter - 1)
            try await staleAgent.save(on: fixture.app.db)

            // Resolve failover from a deliberately stale request model after
            // an observed-state writer advanced the row. The resolver must
            // update only execution ownership, never write the old generation
            // or attachment back over the committed report.
            let staleRequest = try #require(await Volume.find(volumeID, on: fixture.app.db))
            let concurrent = try #require(await Volume.find(volumeID, on: fixture.app.db))
            concurrent.generation += 2
            concurrent.observedGeneration = concurrent.generation
            let concurrentAttachment = DiskAttachment.rbd(
                pool: "rbd", image: "reported-after-request", namespace: "project-a",
                user: "project-a", monEndpoints: clusterResponse.monEndpoints,
                clusterId: clusterID, credentialId: credentialID,
                configPath:
                    "/var/lib/strato/ceph/\(clusterID.uuidString.lowercased())/\(credentialID.uuidString.lowercased())/ceph.conf"
            )
            concurrent.diskAttachment = concurrentAttachment
            try await concurrent.save(on: fixture.app.db)
            let failover = try await VolumeService.resolveAgentHolding(
                staleRequest, on: fixture.app.db)
            #expect(failover.agentID == agentA)
            let preserved = try #require(await Volume.find(volumeID, on: fixture.app.db))
            #expect(preserved.generation == concurrent.generation)
            #expect(preserved.observedGeneration == concurrent.observedGeneration)
            #expect(preserved.diskAttachment == concurrentAttachment)

            try await fixture.app.test(.POST, "/api/volumes/\(volumeID)/resize") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(ResizeVolumeRequest(sizeGB: 20))
            } afterResponse: { response in
                #expect(response.status == .accepted)
            }
            moved = try #require(await Volume.find(volumeID, on: fixture.app.db))
            #expect(moved.reconcilerAgentId == agentA)
            moved.observedGeneration = moved.generation
            moved.status = .available
            moved.convergencePhase = nil
            moved.errorMessage = nil
            moved.failedGeneration = nil
            moved.reconcilerAgentId = agentB
            try await moved.save(on: fixture.app.db)

            try await fixture.app.test(.POST, "/api/volumes/\(volumeID)/snapshot") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    CreateSnapshotRequest(name: "failed-over", description: nil, ttlSeconds: nil))
            } afterResponse: { response in
                #expect(response.status == .accepted)
            }
            let snapshot = try #require(
                await VolumeSnapshot.query(on: fixture.app.db).first())
            #expect(snapshot.agentId == agentA)
            moved = try #require(await Volume.find(volumeID, on: fixture.app.db))
            moved.reconcilerAgentId = agentB
            try await moved.save(on: fixture.app.db)
            vmA.hypervisorId = nil
            try await vmA.save(on: fixture.app.db)
            let snapshotSync = try await fixture.app.desiredStateAssembler.assemble(agentId: agentA)
            let snapshotID = try snapshot.requireID()
            let desiredSnapshot = try #require(
                snapshotSync.snapshots.values.first { $0.snapshotID == snapshotID.uuidString })
            guard case .ceph(let snapshotStorageValue) = desiredSnapshot.volumeStorage.value else {
                Issue.record("Ceph volume snapshot did not carry its parent storage configuration")
                return
            }
            let snapshotStorage = snapshotStorageValue.configuration
            #expect(snapshotStorage.pool == "rbd")
            #expect(snapshotStorage.namespace == "project-a")
            #expect(snapshotStorage.clientName == "client.project-a")

            try await fixture.app.test(.POST, "/api/volumes/\(volumeID)/clone") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(CloneVolumeRequest(name: "failed-over-clone", description: nil))
            } afterResponse: { response in
                #expect(response.status == .accepted)
            }
            #expect(try await Volume.query(on: fixture.app.db).count() == 2)
            #expect(try await VolumeSnapshot.query(on: fixture.app.db).count() == 1)
            let clone = try #require(
                await Volume.query(on: fixture.app.db)
                    .filter(\.$name == "failed-over-clone").first())
            #expect(clone.reconcilerAgentId == agentA)
            #expect(
                try await VolumeReplica.query(on: fixture.app.db)
                    .filter(\.$volume.$id == clone.requireID()).count() == 0)

            // The asynchronous create placement claim must lose cleanly when
            // deletion commits first; it cannot restore Present or generation
            // 1 with a whole-model save.
            let deleteWon = Volume(
                name: "delete-won", description: "placement race",
                projectID: try fixture.project.requireID(), environment: "default",
                size: 1 << 30, format: .raw, volumeType: .data, status: .creating,
                createdByID: try fixture.user.requireID(), poolID: poolID)
            deleteWon.desiredStatus = .absent
            deleteWon.generation = 2
            try await deleteWon.save(on: fixture.app.db)
            let claimed = try await VolumeService.assignInitialCephReconciler(
                volumeID: try deleteWon.requireID(), expectedGeneration: 1,
                agentID: agentA, on: fixture.app.db)
            #expect(!claimed)
            let stillAbsent = try #require(
                await Volume.find(try deleteWon.requireID(), on: fixture.app.db))
            #expect(stillAbsent.desiredStatus == .absent)
            #expect(stillAbsent.generation == 2)
            #expect(stillAbsent.reconcilerAgentId == nil)
        }
    }

    @Test("Ceph pools refuse new storage past the cluster's capacity ceiling, independent of quota")
    func clusterCapacityAdmission() async throws {
        try await withFixture { fixture in
            let cluster = try await registerCluster(fixture)
            #expect(cluster.capacity.state == .unobserved)
            #expect(cluster.capacity.acceptsNewStorage)
            let clusterID = try #require(cluster.id)
            let access = try await configureAccess(fixture)
            let poolID = try #require(access.storagePool.id)
            _ = try await registerCephAgent(fixture, name: "rbd-capacity")
            let projectID = try fixture.project.requireID()
            let gib: Int64 = 1 << 30

            func createVolume(_ name: String, poolId: UUID?) async throws -> (HTTPStatus, String, UUID?) {
                var result: (HTTPStatus, String, UUID?) = (.internalServerError, "", nil)
                try await fixture.app.test(.POST, "/api/volumes") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                    try req.content.encode(
                        CreateVolumeRequest(
                            name: name, description: nil, projectId: projectID, environment: nil,
                            sizeGB: 1, format: poolId == nil ? nil : "raw", volumeType: "data",
                            sourceImageId: nil, iopsTotal: nil, bpsTotal: nil, poolId: poolId))
                } afterResponse: { response in
                    let id =
                        response.status == .accepted
                        ? try response.content.decode(AcceptedMutation<VolumeResponse>.self).resource.id
                        : nil
                    result = (response.status, response.body.string, id)
                }
                return result
            }
            func observe(used: Int64, capacity: Int64 = 100 << 30, at observedAt: Date = Date()) async throws {
                let row = try #require(await CephCluster.find(clusterID, on: fixture.app.db))
                row.capacityBytes = capacity
                row.usedBytes = used
                row.observedAt = observedAt
                try await row.save(on: fixture.app.db)
            }
            func poolCapacity() async throws -> StoragePoolCapacityStatus? {
                var status: StoragePoolCapacityStatus?
                try await fixture.app.test(.GET, "/api/projects/\(projectID)/storage-pools") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                } afterResponse: { response in
                    #expect(response.status == .ok)
                    #expect(!response.body.string.contains("usedBytes"))
                    let pools = try response.content.decode([StoragePoolResponse].self)
                    #expect(pools.first { $0.mode == .local }?.clusterCapacity == nil)
                    status = pools.first { $0.id == poolID }?.clusterCapacity
                }
                return status
            }

            // No observer has written `ceph df` yet: fail open.
            let (unobservedStatus, _, unobservedID) = try await createVolume("unobserved", poolId: poolID)
            #expect(unobservedStatus == .accepted)
            #expect(try await poolCapacity()?.state == .unobserved)
            let volumeID = try #require(unobservedID)
            var placed: Volume?
            for _ in 0..<100 {
                placed = try await Volume.find(volumeID, on: fixture.app.db)
                if placed?.reconcilerAgentId != nil { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            let volume = try #require(placed)
            #expect(volume.reconcilerAgentId != nil)
            volume.observedGeneration = volume.generation
            volume.status = .available
            volume.convergencePhase = nil
            try await volume.save(on: fixture.app.db)

            // Comfortably below the ceiling.
            try await observe(used: 50 * gib)
            #expect(try await poolCapacity()?.state == .available)
            #expect(try await createVolume("headroom", poolId: poolID).0 == .accepted)

            // At 90% every new commitment in the pool is refused with a
            // reason that is not about quota, though no quota is near its limit.
            try await observe(used: 90 * gib)
            let poolStatus = try #require(try await poolCapacity())
            #expect(poolStatus.state == .nearFull)
            #expect(!poolStatus.acceptsNewStorage)
            var clusterRead: CephClusterResponse?
            try await fixture.app.test(.GET, try clusterPath(fixture)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                clusterRead = try response.content.decode(CephClusterResponse.self)
            }
            let observed = try #require(clusterRead).capacity
            #expect(observed.state == .nearFull)
            #expect(observed.usedBytes == 90 * gib)
            #expect(observed.capacityBytes == 100 * gib)
            #expect(observed.usedRatio == 0.9)

            let (refusedStatus, refusedBody, _) = try await createVolume("refused", poolId: poolID)
            #expect(refusedStatus == .conflict)
            #expect(refusedBody.contains("90% full"))
            #expect(refusedBody.contains("separate from your quota"))
            for (path, body) in [
                ("resize", try JSONEncoder().encode(ResizeVolumeRequest(sizeGB: 2))),
                (
                    "snapshot",
                    try JSONEncoder().encode(
                        CreateSnapshotRequest(name: "near-full", description: nil, ttlSeconds: nil))
                ),
                (
                    "clone",
                    try JSONEncoder().encode(
                        CloneVolumeRequest(name: "near-full-clone", description: nil))
                ),
            ] {
                try await fixture.app.test(.POST, "/api/volumes/\(volumeID)/\(path)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                    req.headers.contentType = .json
                    req.body = ByteBuffer(data: body)
                } afterResponse: { response in
                    #expect(response.status == .conflict, "\(path)")
                    #expect(response.body.string.contains("admission limit"), "\(path)")
                }
            }
            #expect(try await Volume.find(volumeID, on: fixture.app.db)?.size == volume.size)
            #expect(try await VolumeSnapshot.query(on: fixture.app.db).count() == 0)
            #expect(try await Volume.query(on: fixture.app.db).count() == 2)

            // The cluster is not the local pool's concern.
            #expect(try await createVolume("local-while-ceph-full", poolId: nil).0 == .accepted)

            // A stale near-full observation fails open rather than blocking
            // every Ceph create behind a dead observer.
            try await observe(used: 90 * gib, at: Date().addingTimeInterval(-3_600))
            #expect(try await poolCapacity()?.state == .stale)
            #expect(try await createVolume("stale", poolId: poolID).0 == .accepted)
        }
    }

    /// Ceph volumes are raw RBD images with no qcow2 layer, so a checkpoint's
    /// machine state has nowhere to live on them (STR-161). The refusal is at
    /// admission, says so plainly, and lifts when the volume is read-only —
    /// libvirt leaves read-only disks out of a snapshot.
    @Test("Checkpointing a QEMU VM with a writable Ceph RBD volume is refused with a clear reason")
    func checkpointRefusedWithCephVolume() async throws {
        try await withFixture { fixture in
            _ = try await registerCluster(fixture)
            let access = try await configureAccess(fixture)
            let poolID = try #require(access.storagePool.id)
            let agentID = try await registerCephAgent(fixture, name: "ceph-ckpt-agent")

            let vm = try await fixture.builder.createVM(name: "ckpt-ceph", project: fixture.project)
            vm.hypervisorId = agentID
            vm.setStatus(.running)
            vm.desiredStatus = .running
            try await vm.save(on: fixture.app.db)
            _ = try await attachBootVolume(to: vm, on: agentID, using: fixture.app.db)

            let volume = Volume(
                name: "ceph-data", description: "", projectID: try fixture.project.requireID(),
                environment: vm.environment, size: 1 << 30, format: .raw, volumeType: .data,
                status: .attached, createdByID: try fixture.user.requireID(), poolID: poolID,
                reconcilerAgentId: agentID)
            volume.$vm.id = try vm.requireID()
            volume.attachedAgentId = agentID
            volume.deviceName = VolumeDeviceName.disk(1).rawValue
            try await volume.save(on: fixture.app.db)

            let path = "/api/vms/\(try vm.requireID().uuidString)/snapshots"
            try await fixture.app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .conflict)
                #expect(response.body.string.contains("'ceph-data' (Ceph RBD) cannot hold one"))
                #expect(response.body.string.contains("not supported yet for VMs with Ceph RBD volumes"))
            }
            #expect(try await VMSnapshot.query(on: fixture.app.db).count() == 0)

            volume.readonly = true
            try await volume.save(on: fixture.app.db)
            try await fixture.app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
            } afterResponse: { response in
                #expect(response.status == .accepted)
            }
        }
    }
}
