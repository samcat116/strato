import Testing
import Vapor
import Fluent
import SQLKit
import Metrics
import MetricsTestKit
import VaporTesting
import StratoShared
import AppTestSupport
@testable import App

/// Tests for the sandbox resource surface (issue #413): `/api/sandboxes` CRUD
/// and lifecycle endpoints return `202 Accepted` with the sandbox and the
/// generation it is converging on, mutations write desired state atomically
/// with their attribution event, the Cedar evaluator guards the routes through
/// the generalized prefix mapping, desired-state syncs carry sandboxes, and
/// observed-state reports settle convergence by generation — all mirroring the
/// VM contracts.
@Suite("Sandbox Tests", .serialized, .postgresFixture)
final class SandboxTests {

    /// The `202` body a sandbox lifecycle mutation answers with (STR-147).
    typealias AcceptedSandbox = AcceptedMutation<SandboxDetailResponse>

    /// Same harness shape as `VMOperationTests`: full middleware stack,
    /// role-binding-backed authorization, API-key auth, one org/project and
    /// one pre-created sandbox.
    private func withSandboxTestApp(
        _ test: (Application, User, Project, Sandbox, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "sandboxuser",
                email: "sandbox@example.com",
                displayName: "Sandbox User",
                isSystemAdmin: false
            )
            let org = try await builder.createOrganization(name: "Sandbox Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)

            let project = try await builder.createProject(
                name: "Sandbox Project",
                description: "Project for sandbox tests",
                organization: org
            )
            let sandbox = try await builder.createSandbox(name: "test-sandbox", project: project)
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, user, project, sandbox, token)

        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    /// Registers an in-memory Firecracker-capable agent and (optionally) maps
    /// the sandbox to it. Returns the agent's UUID string.
    private func registerAgent(
        app: Application,
        sandbox: Sandbox? = nil,
        named agentName: String = "sandbox-agent",
        sandboxCapable: Bool? = nil,
        sandboxNetworkingCapable: Bool? = nil,
        protocolMajor: Int = Int(AgentProtocolCompatibility.major),
        protocolCapabilities: [String] = [],
        architecture: CPUArchitecture? = nil,
        // Recent enough to remap a restored network device (STR-104), which is
        // what a networked fork places on. Tests probing that gate pass an
        // older one; everything else wants a host that is simply current.
        firecrackerVersion: String? = FirecrackerSnapshotFeatures.networkOverridesMinimumVersion
    ) async throws -> String {
        let agentID = try await TestDataBuilder(db: app.db).registerAgent(
            on: app,
            named: agentName,
            hostname: "test-host",
            architecture: architecture,
            hypervisors: [
                HypervisorSupport(
                    type: .firecracker, available: true, accelerated: true,
                    version: firecrackerVersion)
            ],
            // A sandbox NIC is OVN-only, so an agent that can realize one is by
            // construction an overlay host — the two travel together here so a
            // test never has to remember to set both.
            networkCapability: (sandboxNetworkingCapable ?? false) ? .overlay : nil,
            protocolMajor: protocolMajor,
            protocolCapabilities: protocolCapabilities,
            sandboxCapable: sandboxCapable,
            sandboxNetworkingCapable: sandboxNetworkingCapable)
        // Establish inventory before placement; subsequent absence is ordinary reconciliation.
        await app.agentService.applyObservedStateReport(
            try report(agentId: agentID, sandboxes: []), fromAgentKey: agentKey(agentName))
        if let sandbox {
            sandbox.hypervisorId = agentID
            try await sandbox.save(on: app.db)
        }
        return agentID
    }

    private func report(
        agentId: String,
        sandboxes: [ObservedSandboxState]
    ) throws -> MessageEnvelope {
        let report = ObservedStateReport(
            agentId: agentId,
            vms: [],
            sandboxes: sandboxes,
            resources: AgentResources(
                totalCPU: 16, availableCPU: 12,
                totalMemory: 1 << 34, availableMemory: 1 << 33,
                totalDisk: 1 << 40, availableDisk: 1 << 39
            )
        )
        return try MessageEnvelope(message: report)
    }

    /// Waits for the background task to resolve the sandbox to `expected`.
    /// The operation row and the sandbox row are written separately, so tests
    /// must poll the row they assert on.
    private func pollSandboxStatus(
        _ sandboxID: UUID, until expected: SandboxStatus, on db: any Database
    ) async throws {
        for _ in 0..<100 {
            if let sandbox = try await Sandbox.find(sandboxID, on: db), sandbox.status == expected {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Sandbox \(sandboxID) never reached status \(expected.rawValue)")
    }

    /// Waits for the background dispatch to degrade the sandbox — the shape a
    /// failed mutation takes now that there is no operation row to fail
    /// (STR-147).
    private func pollSandboxDegraded(_ sandboxID: UUID, on db: any Database) async throws {
        for _ in 0..<100 {
            if let sandbox = try await Sandbox.find(sandboxID, on: db),
                sandbox.conditions.degraded != nil
            {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Sandbox \(sandboxID) never went degraded")
    }

    /// Waits for the delete's background dispatch to reap the row.
    private func pollSandboxRemoved(_ sandboxID: UUID, on db: any Database) async throws {
        for _ in 0..<100 {
            if try await Sandbox.find(sandboxID, on: db) == nil { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Sandbox \(sandboxID) was never removed")
    }

    // MARK: - Desired state reversion

    @Test("revertDesiredToObserved leaves a satisfied desired state alone")
    func revertRespectsExited() async throws {
        try await withSandboxTestApp { _, _, _, sandbox, _ in
            // `.exited` satisfies desired `.running`, so a failed unrelated
            // operation must not flip desired to `.stopped`.
            sandbox.setFixtureDesiredStatus(.running)
            sandbox.setStatus(.exited)
            #expect(sandbox.revertDesiredToObserved() == false)
            #expect(sandbox.desiredStatus == .running)

            // A failed delete's `.absent` is never abandoned (issue #734):
            // reverting it would resurrect a sandbox the user deleted, and the
            // reconciler would recreate a blank one once the agent had torn it
            // down. The generation must not move either.
            sandbox.setStatus(.running)
            sandbox.setFixtureDesiredStatus(.absent)
            let generation = sandbox.generation
            #expect(sandbox.revertDesiredToObserved() == false)
            #expect(sandbox.desiredStatus == .absent)
            #expect(sandbox.generation == generation)
        }
    }

    // MARK: - Scheduler gating (issue #415)

    @Test("Registration persists the advertised sandbox capability and its absence clears it")
    func registrationPersistsSandboxCapability() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let agentId = try await registerAgent(app: app, named: "capable-agent", sandboxCapable: true)
            let registered = try await Agent.find(UUID(uuidString: agentId), on: app.db)
            #expect(registered?.sandboxCapable == true)

            // Re-registration without the flag (e.g. the guest image was
            // removed, or the agent was downgraded) must clear it.
            _ = try await registerAgent(app: app, named: "capable-agent", sandboxCapable: nil)
            let reRegistered = try await Agent.find(UUID(uuidString: agentId), on: app.db)
            #expect(reRegistered?.sandboxCapable == false)
        }
    }

    @Test("createSandbox places onto a sandbox-capable agent")
    func createSandboxPlacesOnCapableAgent() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            let agentId = try await registerAgent(app: app, named: "runtime-agent", sandboxCapable: true)

            try await app.workloadPlacement.createSandbox(sandbox: sandbox, db: app.db)

            let placed = try await Sandbox.find(sandbox.id, on: app.db)
            #expect(placed?.hypervisorId == agentId)
        }
    }

    @Test("createSandbox refuses a Firecracker fleet that never advertised the runtime")
    func createSandboxRefusesRuntimelessFleet() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            // Firecracker-capable and current protocol, but no sandboxCapable —
            // e.g. a v5 build without the runtime, or no guest image on disk.
            _ = try await registerAgent(app: app, named: "runtimeless-agent", sandboxCapable: nil)

            do {
                try await app.workloadPlacement.createSandbox(sandbox: sandbox, db: app.db)
                Issue.record("Expected schedulingFailed error")
            } catch let error as AgentServiceError {
                guard case .schedulingFailed(let reason) = error else {
                    Issue.record("Expected schedulingFailed, got \(error)")
                    return
                }
                #expect(reason.contains("sandbox runtime"))
            }

            let unplaced = try await Sandbox.find(sandbox.id, on: app.db)
            #expect(unplaced?.hypervisorId == nil)
        }
    }

    // MARK: - Sandbox networking gating (STR-103)

    @Test("Registration persists the sandbox-networking capability separately, and its absence clears it")
    func registrationPersistsSandboxNetworkingCapability() async throws {
        try await withSandboxTestApp { app, _, _, _, _ in
            let agentId = try await registerAgent(
                app: app, named: "networked-agent", sandboxCapable: true, sandboxNetworkingCapable: true)
            let registered = try await Agent.find(UUID(uuidString: agentId), on: app.db)
            #expect(registered?.sandboxNetworkingCapable == true)

            // A guest-image rollback, OVN going down, or the jailer no longer
            // resolving must be able to take the flag back down. The runtime
            // capability is unaffected — that is the whole reason these are two
            // signals rather than one.
            _ = try await registerAgent(
                app: app, named: "networked-agent", sandboxCapable: true, sandboxNetworkingCapable: nil)
            let reRegistered = try await Agent.find(UUID(uuidString: agentId), on: app.db)
            #expect(reRegistered?.sandboxNetworkingCapable == false)
            #expect(reRegistered?.sandboxCapable == true)
        }
    }

    @Test("createSandbox refuses to place a networked sandbox on a fleet that cannot realize a NIC")
    func createSandboxRefusesNetworkedSandboxOnIncapableFleet() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, _ in
            // Overlay is healthy, but the stronger sandbox-NIC capability is
            // absent because the jailer/guest-image requirements are not met.
            _ = try await TestDataBuilder(db: app.db).registerAgent(
                on: app,
                named: "no-sandbox-net",
                hypervisors: [
                    HypervisorSupport(
                        type: .firecracker, available: true, accelerated: true,
                        version: FirecrackerSnapshotFeatures.networkOverridesMinimumVersion)
                ],
                networkCapability: .overlay,
                sandboxCapable: true,
                sandboxNetworkingCapable: false)

            let network = try await self.projectNetwork(project: project, on: app.db)
            try await SandboxNetworkInterface(
                sandboxID: try sandbox.requireID(), logicalNetworkID: try network.requireID(),
                macAddress: "00:0c:29:ab:cd:22"
            ).save(on: app.db)

            do {
                try await app.workloadPlacement.createSandbox(sandbox: sandbox, db: app.db)
                Issue.record("Expected schedulingFailed error")
            } catch let error as AgentServiceError {
                guard case .schedulingFailed(let reason) = error else {
                    Issue.record("Expected schedulingFailed, got \(error)")
                    return
                }
                #expect(reason.contains("sandbox a NIC"))
            }

            // Refused, not degraded: booting it unnetworked would leave the API
            // reporting an address the workload never gets.
            let unplaced = try await Sandbox.find(sandbox.id, on: app.db)
            #expect(unplaced?.hypervisorId == nil)
        }
    }

    @Test("The default disk size is given only on a host that applies it", arguments: [true, false])
    func placementGivesDefaultDisk(current: Bool) async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            let agentId = try await registerAgent(
                app: app, named: "host", sandboxCapable: true,
                protocolCapabilities: current ? [AgentProtocolCompatibility.sandboxDiskSize] : [])

            try await app.workloadPlacement.createSandbox(sandbox: sandbox, db: app.db)

            let placed = try #require(await Sandbox.find(sandbox.id, on: app.db))
            let expected: Int64? = current ? 10 << 30 : nil
            #expect(placed.hypervisorId == agentId)
            #expect(placed.disk == expected)
            #expect(placed.buildSpec().optionalDiskBytes == expected)
        }
    }

    @Test("A sandbox that names a disk size waits for a host that applies it")
    func chosenDiskSizeNeedsCurrentHost() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            _ = try await registerAgent(app: app, named: "old", sandboxCapable: true)
            sandbox.disk = 20 << 30
            try await sandbox.save(on: app.db)

            await #expect(throws: (any Error).self) {
                try await app.workloadPlacement.createSandbox(sandbox: sandbox, db: app.db)
            }
            #expect(try await Sandbox.find(sandbox.id, on: app.db)?.hypervisorId == nil)

            let current = try await registerAgent(
                app: app, named: "current", sandboxCapable: true,
                protocolCapabilities: [AgentProtocolCompatibility.sandboxDiskSize])
            try await app.workloadPlacement.createSandbox(sandbox: sandbox, db: app.db)
            let placed = try #require(await Sandbox.find(sandbox.id, on: app.db))
            #expect(placed.hypervisorId == current)
            #expect(placed.disk == 20 << 30)
        }
    }

    /// The same fleet still hosts sandboxes — the constraint is a property of
    /// the workload's NIC, not of the host's ability to run sandboxes at all.
    @Test("A network-free sandbox still places on an agent that cannot realize a NIC")
    func createSandboxPlacesNetworkFreeOnNetworklessAgent() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            let agentId = try await registerAgent(
                app: app, named: "no-sandbox-net", sandboxCapable: true, sandboxNetworkingCapable: nil)

            try await app.workloadPlacement.createSandbox(sandbox: sandbox, db: app.db)

            let placed = try await Sandbox.find(sandbox.id, on: app.db)
            #expect(placed?.hypervisorId == agentId)
        }
    }

    @Test("createSandbox places a networked sandbox on the agent that advertises sandbox networking")
    func createSandboxPlacesNetworkedOnCapableAgent() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, _ in
            _ = try await registerAgent(
                app: app, named: "no-sandbox-net", sandboxCapable: true, sandboxNetworkingCapable: nil)
            let capableId = try await registerAgent(
                app: app, named: "sandbox-net", sandboxCapable: true, sandboxNetworkingCapable: true)

            let network = try await self.projectNetwork(project: project, on: app.db)
            try await SandboxNetworkInterface(
                sandboxID: try sandbox.requireID(), logicalNetworkID: try network.requireID(),
                macAddress: "00:0c:29:ab:cd:33"
            ).save(on: app.db)

            try await app.workloadPlacement.createSandbox(sandbox: sandbox, db: app.db)

            let placed = try await Sandbox.find(sandbox.id, on: app.db)
            #expect(placed?.hypervisorId == capableId)
        }
    }

    // MARK: - Create

    @Test("POST /api/sandboxes returns 202 with a pending create operation")
    func createReturnsAccepted() async throws {
        try await withSandboxTestApp { app, user, project, _, token in
            var accepted: AcceptedSandbox?
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "worker",
                    "image": "ghcr.io/acme/worker:v3",
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedSandbox.self)
            }

            let body = try #require(accepted)
            // The generation the client waits for, and the mutation id the
            // operations façade still answers for.
            #expect(body.targetGeneration == 1)
            #expect(body.resource.conditions.targetGeneration == 1)

            let sandbox = try #require(await Sandbox.find(body.resource.id!, on: app.db))
            #expect(sandbox.name == "worker")
            #expect(sandbox.image == "ghcr.io/acme/worker:v3")
            // The default waits for a host that is known to apply it.
            #expect(sandbox.disk == nil)
            #expect(body.resource.disk == nil)
            #expect(sandbox.desiredStatus == .stopped)
            #expect(sandbox.generation == 1)
            #expect(sandbox.observedGeneration == 0)
            #expect(sandbox.$project.id == project.id)

            // Creating it gives its creator no role on it (STR-582).
            #expect(try await grantsOnSingleResources(on: app.db) == [])

            // No schedulable agent exists, so background placement must degrade
            // the sandbox and surface it as error.
            try await self.pollSandboxStatus(body.resource.id!, until: .error, on: app.db)
            let degraded = try #require(await Sandbox.find(body.resource.id!, on: app.db))
            #expect(degraded.conditions.degraded != nil)
        }
    }

    @Test("POST /api/sandboxes forks a ready snapshot with new identity and pinned placement")
    func createFromSnapshot() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let agentId = try await registerAgent(
                app: app,
                sandbox: source,
                named: "fork-agent",
                sandboxCapable: true,
                // The fork below names a network, so it gets a NIC — and since
                // STR-103 that constrains placement to a host that can realize
                // one.
                sandboxNetworkingCapable: true,
                protocolCapabilities: [AgentProtocolCompatibility.sandboxDiskSize],
                architecture: CPUArchitecture.current)

            source.imageDigest = "sha256:" + String(repeating: "a", count: 64)
            source.cpus = 3
            source.memory = 2 * 1024 * 1024 * 1024
            source.disk = 20 << 30
            source.entrypoint = ["/usr/bin/worker"]
            source.cmd = ["--serve"]
            source.env = ["MODE": "source"]
            source.workingDir = "/srv"
            try await source.save(on: app.db)

            let sourceNetwork = try await self.projectNetwork(project: project, on: app.db)
            let sourceNIC = SandboxNetworkInterface(
                sandboxID: source.id!,
                logicalNetworkID: try sourceNetwork.requireID(),
                macAddress: "52:54:00:00:00:01")
            try await sourceNIC.save(on: app.db)

            let snapshot = SandboxSnapshot(
                name: "fork-point",
                sandboxID: source.id!,
                projectID: project.id!,
                environment: source.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.architecture = CPUArchitecture.current.protocolValue
            snapshot.guestControlProtocolVersion =
                SandboxGuestControlProtocol.currentVersion
            snapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
            try await snapshot.save(on: app.db)

            var accepted: AcceptedSandbox?
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "worker-fork",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                    "networkId": try sourceNetwork.requireID().uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedSandbox.self)
            }

            let body = try #require(accepted)
            let forkID = body.resource.id!
            var fork = try #require(await Sandbox.find(forkID, on: app.db))
            #expect(fork.restoredFromSnapshotId == snapshot.id)
            #expect(fork.image == source.image)
            #expect(fork.imageDigest == source.imageDigest)
            #expect(fork.cpus == source.cpus)
            #expect(fork.memory == source.memory)
            #expect(fork.disk == source.disk)
            #expect(fork.entrypoint == source.entrypoint)
            #expect(fork.cmd == source.cmd)
            #expect(fork.env == source.env)
            #expect(fork.workingDir == source.workingDir)
            #expect(fork.desiredStatus == .running)
            #expect(fork.generation == 1)

            for _ in 0..<100 where fork.hypervisorId == nil {
                try await Task.sleep(for: .milliseconds(20))
                fork = try #require(await Sandbox.find(forkID, on: app.db))
            }
            #expect(fork.hypervisorId == agentId)

            let desired = try await app.desiredStateAssembler.assemble(agentId: agentId)
            let forkState = try #require(desired.sandboxes.values.first { $0.sandboxID == forkID.uuidString })
            let expectedRef = SandboxSnapshotRef(
                snapshotId: snapshot.id!, sourceSandboxId: source.id!)
            #expect(forkState.spec.restoreFrom == expectedRef)
            #expect(!forkState.hasRegistryCredential)

            let forkNIC = try #require(
                await SandboxNetworkInterface.query(on: app.db)
                    .filter(\.$sandbox.$id == forkID)
                    .first())
            #expect(forkNIC.macAddress != sourceNIC.macAddress)
            #expect(forkNIC.deviceName == "net0")
        }
    }

    /// STR-382. The checkpoint's memory holds the source's private key, and a
    /// fork is a different principal, so the fork waits out the certificate.
    @Test("A fork is refused while the checkpoint's credential is live, and admitted once it expires")
    func forkWaitsForCheckpointedCredentialToExpire() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let agentId = try await registerAgent(
                app: app, sandbox: source, named: "fence-agent", sandboxCapable: true,
                architecture: CPUArchitecture.current)
            let snapshot = SandboxSnapshot(
                name: "held-an-svid", sandboxID: source.id!, projectID: project.id!,
                environment: source.environment, agentId: agentId, createdByID: user.id!)
            snapshot.status = .ready
            snapshot.architecture = CPUArchitecture.current.protocolValue
            snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
            snapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
            snapshot.guestCredentialNotAfter = Date().addingTimeInterval(1800)
            try await snapshot.save(on: app.db)

            func fork(_ name: String, _ check: @escaping (TestingHTTPResponse) throws -> Void) async throws {
                try await app.test(.POST, "/api/sandboxes") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode([
                        "name": name,
                        "restoreFrom": snapshot.id!.uuidString,
                        "projectId": project.id!.uuidString,
                    ])
                } afterResponse: {
                    try check($0)
                }
            }

            try await fork("too-early") { res in
                #expect(res.status == .conflict)
                let retryAfter = try #require(res.headers.first(name: "Retry-After").flatMap(Int.init))
                #expect((1700...1801).contains(retryAfter))
                #expect(res.body.string.contains("identity credential"))
            }
            let refused = try await Sandbox.query(on: app.db)
                .filter(\.$restoredFromSnapshotId == snapshot.id).count()
            #expect(refused == 0)

            // The same principal may still rewind to it.
            try await app.test(.POST, "/api/sandboxes/\(source.id!)/snapshots/\(snapshot.id!)/restore") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }
            let restored = try #require(await Sandbox.find(source.id, on: app.db))
            restored.observedGeneration = restored.generation
            try await restored.save(on: app.db)

            snapshot.guestCredentialNotAfter = Date().addingTimeInterval(-1)
            try await snapshot.save(on: app.db)
            try await fork("after-expiry") { res in
                #expect(res.status == .accepted)
            }
        }
    }

    @Test("Fork refuses machine overrides")
    func createFromSnapshotGuards() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let agent = try await registerAgent(
                app: app,
                sandbox: source,
                named: "fork-agent",
                sandboxCapable: true)
            let snapshot = SandboxSnapshot(
                name: "fork-checkpoint",
                sandboxID: source.id!,
                projectID: project.id!,
                environment: source.environment,
                agentId: agent,
                createdByID: user.id!)
            snapshot.status = .ready
            try await snapshot.save(on: app.db)

            // A fork resumes the checkpointed machine, so a spec override the
            // restore cannot honor is refused outright.
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "invalid-fork",
                    "restoreFrom": snapshot.id!.uuidString,
                    "image": "docker.io/library/alpine:latest",
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("Fork refuses a checkpoint whose guest is not on the exact current protocol")
    func createFromSnapshotRejectsLegacyGuest() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let agentId = try await registerAgent(
                app: app,
                sandbox: source,
                named: "current-agent-with-legacy-guest",
                sandboxCapable: true)
            let snapshot = SandboxSnapshot(
                name: "legacy-guest-checkpoint",
                sandboxID: source.id!,
                projectID: project.id!,
                environment: source.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion =
                SandboxGuestControlProtocol.currentVersion - 1
            snapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
            try await snapshot.save(on: app.db)

            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "unsafe-fork",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("unsupported guest control protocol"))
                #expect(res.body.string.contains("Delete this snapshot and recapture"))
            }
        }
    }

    /// A snapshot load can repoint a network device at a different host TAP,
    /// but it can neither add nor drop one (STR-104) — so a fork that
    /// disagrees with its source about having a NIC is unbootable, and the
    /// agent refuses it permanently. Saying so on the request that asked for
    /// it is the difference between a 409 and a degraded sandbox.
    @Test("Fork refuses a NIC the checkpoint has no device for")
    func createFromSnapshotRejectsNICOnNetworklessCheckpoint() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let agentId = try await registerAgent(
                app: app, sandbox: source, named: "networkless-source-agent",
                sandboxCapable: true, sandboxNetworkingCapable: true)
            // `source` is created without a NIC.
            let network = try await self.projectNetwork(project: project, on: app.db)
            let snapshot = try await self.readySnapshot(
                named: "networkless-checkpoint", source: source, project: project, user: user,
                agentId: agentId, on: app.db)

            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "grown-a-nic",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                    "networkId": try network.requireID().uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("cannot grow one on restore"))
            }
        }
    }

    /// The other side of the shape rule: the restore cannot *drop* the
    /// checkpoint's device either, so the NIC is part of what a fork inherits —
    /// like its image and machine shape — rather than something the caller has
    /// to remember to re-request. The fork still gets its own MAC and IPAM
    /// allocation; sharing those with a possibly-live source is exactly what
    /// re-identification exists to prevent.
    @Test("Fork inherits the source's network when it names none")
    func createFromSnapshotInheritsTheSourceNetwork() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let agentId = try await registerAgent(
                app: app, sandbox: source, named: "networked-source-agent",
                sandboxCapable: true, sandboxNetworkingCapable: true,
                architecture: CPUArchitecture.current)
            let network = try await self.projectNetwork(project: project, on: app.db)
            let sourceNIC = SandboxNetworkInterface(
                sandboxID: source.id!,
                logicalNetworkID: try network.requireID(),
                macAddress: "52:54:00:00:00:11")
            try await sourceNIC.save(on: app.db)
            let snapshot = try await self.readySnapshot(
                named: "networked-checkpoint", source: source, project: project, user: user,
                agentId: agentId, on: app.db)

            var accepted: AcceptedSandbox?
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "inherits-the-nic",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedSandbox.self)
            }

            let forkID = try #require(accepted).resource.id!
            let forkNIC = try #require(
                await SandboxNetworkInterface.query(on: app.db)
                    .filter(\.$sandbox.$id == forkID)
                    .first())
            #expect(forkNIC.logicalNetworkID == (try network.requireID()))
            #expect(forkNIC.macAddress != sourceNIC.macAddress)
        }
    }

    /// Capturing a networked checkpoint needs nothing special, but forking one
    /// needs `network_overrides` on the load — so a snapshot can sit on a host
    /// that cannot fork it. Without this gate the only signal is a permanent
    /// agent-side refusal the caller sees as a degraded sandbox.
    @Test("Fork refuses a networked snapshot pinned to a pre-1.12 Firecracker host")
    func createFromSnapshotRejectsNetworkedForkOnOldFirecracker() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let agentId = try await registerAgent(
                app: app, sandbox: source, named: "pre-1-12-firecracker-agent",
                sandboxCapable: true, sandboxNetworkingCapable: true,
                firecrackerVersion: "1.11.0")
            let network = try await self.projectNetwork(project: project, on: app.db)
            try await SandboxNetworkInterface(
                sandboxID: source.id!,
                logicalNetworkID: try network.requireID(),
                macAddress: "52:54:00:00:00:13"
            ).save(on: app.db)
            let snapshot = try await self.readySnapshot(
                named: "old-vmm-checkpoint", source: source, project: project, user: user,
                agentId: agentId, on: app.db)

            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "unremappable-fork",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("cannot point a restored network device"))
            }
        }
    }

    /// The gate is scoped to the remap, not to forking: the same host forks a
    /// network-free checkpoint perfectly well, because nothing on that path
    /// touches `network_overrides`.
    @Test("A network-free fork is unaffected by the host's Firecracker version")
    func createFromSnapshotAllowsNetworkFreeForkOnOldFirecracker() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let agentId = try await registerAgent(
                app: app, sandbox: source, named: "pre-1-12-firecracker-agent-networkless",
                sandboxCapable: true, firecrackerVersion: "1.11.0")
            let snapshot = try await self.readySnapshot(
                named: "old-vmm-networkless-checkpoint", source: source, project: project,
                user: user, agentId: agentId, on: app.db)

            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "networkless-fork",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }
        }
    }

    @Test("A fork is a new principal: its own registration, none of its source's grants")
    func forkGetsItsOwnInstanceIdentity() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            // The fixture source was inserted directly, so give it the
            // registration the create path would have written, and a grant
            // held by that principal — the thing a fork must not inherit.
            let sourceID = try source.requireID()
            let sourceRegistration = try await GuestIdentity.register(
                sandboxID: sourceID, organizationID: project.$organization.id, createdBy: user.id,
                configuration: app.controlPlaneConfiguration, on: app.db)
            let sourcePrincipalID = try sourceRegistration.requireID()
            try await RoleBindingService.grant(
                principalType: .workload, principalID: sourcePrincipalID, role: .viewer,
                nodeType: .project, nodeID: try project.requireID(), createdBy: user.id, on: app.db)

            let agentId = try await registerAgent(
                app: app, sandbox: source, named: "identity-fork-agent", sandboxCapable: true)
            let snapshot = try await self.readySnapshot(
                named: "identity-fork-point", source: source, project: project,
                user: user, agentId: agentId, on: app.db)

            var accepted: AcceptedSandbox?
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "identity-fork",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedSandbox.self)
            }
            let forkID = try #require(accepted?.resource.id)

            let forkRegistration = try #require(
                await WorkloadRegistration.query(on: app.db).filter(\.$sandbox.$id == forkID).first())
            let forkPrincipalID = try forkRegistration.requireID()
            #expect(forkPrincipalID != sourcePrincipalID)
            #expect(forkRegistration.kind == .workload)
            #expect(
                forkRegistration.spiffeID
                    == GuestIdentity.spiffeID(forSandbox: forkID, trustDomain: PlatformTrustDomain.current))
            #expect(accepted?.resource.spiffeId == forkRegistration.spiffeID)

            // The source's identity is untouched: same row, same URI, still
            // pointing at the source.
            let sourceAfter = try #require(await WorkloadRegistration.find(sourcePrincipalID, on: app.db))
            #expect(sourceAfter.$sandbox.id == sourceID)
            #expect(sourceAfter.spiffeID == sourceRegistration.spiffeID)

            // And no grant followed the checkpoint into the fork.
            let forkGrants = try await RoleBinding.query(on: app.db)
                .filter(\.$principalType == IAMPrincipalType.workload.rawValue)
                .filter(\.$principalID == forkPrincipalID)
                .count()
            #expect(forkGrants == 0)
            let sourceGrants = try await RoleBinding.query(on: app.db)
                .filter(\.$principalType == IAMPrincipalType.workload.rawValue)
                .filter(\.$principalID == sourcePrincipalID)
                .count()
            #expect(sourceGrants == 1)
            // Nor did the person who forked it get a role on it.
            #expect(try await grantsOnSingleResources(on: app.db) == [])
        }
    }

    @Test("Fork refuses a checkpoint captured without the jailed layout")
    func createFromSnapshotRejectsUnjailedLayout() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let agentId = try await registerAgent(
                app: app,
                sandbox: source,
                named: "current-agent-with-unjailed-snapshot",
                sandboxCapable: true)
            let snapshot = SandboxSnapshot(
                name: "unjailed-checkpoint",
                sandboxID: source.id!,
                projectID: project.id!,
                environment: source.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
            try await snapshot.save(on: app.db)

            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "unsafe-layout-fork",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("fork-compatible jailed layout"))
            }
        }
    }

    @Test("Fork of an exported snapshot survives losing its owning agent")
    func createFromExportedSnapshotWithoutAgent() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            // No agent at all: the snapshot's export record is the only
            // viable restore source (issue #428). The create is accepted;
            // background placement then fails because no schedulable agent
            // exists, which is the scheduling contract, not the gate's.
            let snapshot = SandboxSnapshot(
                name: "durable-checkpoint",
                sandboxID: source.id!,
                projectID: project.id!,
                environment: source.environment,
                agentId: nil,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
            snapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
            snapshot.exportedArtifacts = SandboxSnapshotArtifactKind.knownCases.map {
                SandboxSnapshotExportedArtifact(
                    kind: $0, sizeBytes: 16, sha256: String(repeating: "0", count: 64))
            }
            snapshot.exportedAt = Date()
            try await snapshot.save(on: app.db)

            var accepted: AcceptedSandbox?
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "durable-fork",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedSandbox.self)
            }
            let body = try #require(accepted)
            let fork = try #require(await Sandbox.find(body.resource.id!, on: app.db))
            #expect(fork.restoredFromSnapshotId == snapshot.id)
        }
    }

    @Test("Fork with neither an owning agent nor an export is refused")
    func createFromSnapshotRefusedWithoutAgentOrExport() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let snapshot = SandboxSnapshot(
                name: "stranded-checkpoint",
                sandboxID: source.id!,
                projectID: project.id!,
                environment: source.environment,
                agentId: nil,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
            snapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
            try await snapshot.save(on: app.db)

            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "stranded-fork",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("export"))
            }
        }
    }

    @Test("Create validates the CPU template and persists the normalized value")
    func createValidatesCPUTemplate() async throws {
        try await withSandboxTestApp { app, _, project, _, token in
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "bogus-template",
                    "image": "ghcr.io/acme/worker:v3",
                    "projectId": project.id!.uuidString,
                    "cpuTemplate": "SUPERFAST",
                ])
            } afterResponse: { res in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("cpuTemplate"))
            }

            var accepted: AcceptedSandbox?
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "templated",
                    "image": "ghcr.io/acme/worker:v3",
                    "projectId": project.id!.uuidString,
                    "cpuTemplate": "t2",
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedSandbox.self)
            }
            let body = try #require(accepted)
            let created = try #require(await Sandbox.find(body.resource.id!, on: app.db))
            #expect(created.cpuTemplate == "T2")

            // The template travels on the wire spec (issue #428).
            #expect(created.buildSpec().cpuTemplate == "T2")
            // Snapshot memory may be shared inside the project only (STR-273).
            #expect(created.buildSpec().memorySharingScope == project.id?.uuidString)
        }
    }

    @Test("Fork transaction rechecks destructive source transitions")
    func createFromSnapshotRechecksLineage() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let agentId = try await registerAgent(
                app: app,
                sandbox: source,
                named: "lineage-lock-agent",
                sandboxCapable: true)
            let snapshot = SandboxSnapshot(
                name: "lineage-lock-checkpoint",
                sandboxID: source.id!,
                projectID: project.id!,
                environment: source.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion =
                SandboxGuestControlProtocol.currentVersion
            snapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
            try await snapshot.save(on: app.db)

            source.desiredStatus = .absent
            try await source.save(on: app.db)
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "fork-during-source-delete",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("source sandbox is being deleted"))
            }

            source.desiredStatus = .running
            // An in-place restore in flight: `requestRestore` bumps both the
            // restore nonce and the generation, and the agent has not confirmed
            // the latter. That window is what used to be a pending `restore`
            // operation row (STR-152).
            source.requestFixtureRestore(snapshotID: snapshot.id!)
            try await source.save(on: app.db)
            _ = try await ResourceEvent.record(
                .restore, resourceKind: .sandbox, resourceID: source.requireID(),
                actor: .user(try user.requireID()), on: app.db)
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "fork-during-source-restore",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("being restored in place"))
            }
        }
    }

    /// A restore is not consumed by being superseded — the agent applies one
    /// only when the workload is wanted running, so a stop makes it *wait*
    /// (`Reconciliation.planWorkloadSteps`). The guard therefore has to key on
    /// the newest `.restore`, not on the newest mutation: keying on the latter
    /// would let a `.shutdown` issued after the restore hide it and admit a
    /// fork the retired operation row refused.
    @Test("A restore hidden behind a newer mutation still blocks a fork")
    func createFromSnapshotBlockedByRestoreBehindNewerMutation() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let agentId = try await registerAgent(
                app: app,
                sandbox: source,
                named: "superseded-restore-agent",
                sandboxCapable: true)
            let snapshot = SandboxSnapshot(
                name: "superseded-restore-checkpoint",
                sandboxID: source.id!,
                projectID: project.id!,
                environment: source.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion =
                SandboxGuestControlProtocol.currentVersion
            snapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
            try await snapshot.save(on: app.db)

            let sourceID = try source.requireID()
            let userID = try user.requireID()

            // The restore is requested first...
            source.requestFixtureRestore(snapshotID: snapshot.id!)
            try await source.save(on: app.db)
            _ = try await ResourceEvent.record(
                .restore, resourceKind: .sandbox, resourceID: sourceID,
                actor: .user(userID), on: app.db)

            // ...then a stop lands on top of it, making `.shutdown` the newest
            // recorded mutation while the restore is still unapplied.
            source.setFixtureDesiredStatus(.stopped)
            try await source.save(on: app.db)
            _ = try await ResourceEvent.record(
                .shutdown, resourceKind: .sandbox, resourceID: sourceID,
                actor: .user(userID), on: app.db)

            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "fork-behind-superseded-restore",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("being restored in place"))
            }
        }
    }

    /// The other half of the restore guard: it has to *close*. The operation
    /// row it used to read closed when an RPC returned; the nonce closes when
    /// the agent reports the generation, which is the only signal that the
    /// source's rootfs has stopped moving.
    @Test("A converged restore stops blocking forks of the source")
    func createFromSnapshotAllowedOnceRestoreConverges() async throws {
        try await withSandboxTestApp { app, user, project, source, token in
            let agentId = try await registerAgent(
                app: app,
                sandbox: source,
                named: "restore-converged-agent",
                sandboxCapable: true)
            let snapshot = SandboxSnapshot(
                name: "converged-restore-checkpoint",
                sandboxID: source.id!,
                projectID: project.id!,
                environment: source.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion =
                SandboxGuestControlProtocol.currentVersion
            snapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
            try await snapshot.save(on: app.db)

            source.setStatus(.running)
            source.requestFixtureRestore(snapshotID: snapshot.id!)
            // The agent applied the nonce and reported the generation back.
            source.observedGeneration = source.generation
            try await source.save(on: app.db)
            _ = try await ResourceEvent.record(
                .restore, resourceKind: .sandbox, resourceID: source.requireID(),
                actor: .user(try user.requireID()), on: app.db)

            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "fork-after-source-restore",
                    "restoreFrom": snapshot.id!.uuidString,
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }
        }
    }

    @Test("POST /api/sandboxes rejects an empty image reference")
    func createRejectsEmptyImage() async throws {
        try await withSandboxTestApp { app, _, project, _, token in
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "worker",
                    "image": "   ",
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    // MARK: - Lifecycle: 202 + dispatch failure recording

    @Test("POST /api/sandboxes/:id/start returns 202 and fails fast without an agent")
    func startFailsFastWithoutAgent() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            var mutationId: UUID?

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!)/start") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
                let body = try res.content.decode(AcceptedSandbox.self)
                #expect(body.resource.id == sandbox.id)
                #expect(!body.resource.conditions.converged)
                mutationId = body.mutationId
            }

            // No agent is mapped, so the background dispatch degrades the
            // sandbox and realigns desired state with observed.
            _ = mutationId

            for _ in 0..<100 {
                if let refreshed = try await Sandbox.find(sandbox.id, on: app.db),
                    refreshed.desiredStatus == .stopped
                {
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let refreshed = try #require(await Sandbox.find(sandbox.id, on: app.db))
            #expect(refreshed.desiredStatus == .stopped)
            #expect(refreshed.conditions.degraded?.reason.isEmpty == false)
        }
    }

    @Test("POST start is rejected (400) while the sandbox is running")
    func startRejectedWhileRunning() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            sandbox.setStatus(.running)
            try await sandbox.save(on: app.db)

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!)/start") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    /// `Error` means the agent could not confirm the sandbox, which very often
    /// means its guest is still running — a failed checkpoint used to land one
    /// there while the microVM kept serving. Refusing the stop left deletion as
    /// the only way out (STR-194); the start guard already made this exception.
    @Test("POST stop is accepted for a sandbox whose state could not be confirmed")
    func stopAcceptedWhileErrored() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            sandbox.setStatus(.error)
            try await sandbox.save(on: app.db)

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!)/stop") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }

            let shutdown = try await ResourceEvent.latest(
                .requested, resourceKind: .sandbox, resourceID: sandbox.id!, on: app.db)
            #expect(shutdown?.mutation == .shutdown)
        }
    }

    @Test("A pending snapshot operation no longer blocks a lifecycle mutation")
    func pendingOperationDoesNotBlockLifecycleMutation() async throws {
        try await withSandboxTestApp { app, user, _, sandbox, token in
            // Running, so the stop below passes its state guard.
            sandbox.setStatus(.running)
            try await sandbox.save(on: app.db)

            // A mutation in flight: desired state moved and the agent has not
            // confirmed it, which is what the operation mutex used to key on.
            sandbox.setFixtureDesiredStatus(.running)
            sandbox.extendConvergenceDeadline(by: 600)
            try await sandbox.save(on: app.db)

            // The double-submit `409` went with the operation row (STR-147):
            // desired state is level-triggered, so the stop is accepted and the
            // agent converges on whichever write lands last.
            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!)/stop") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }

            let shutdown = try await ResourceEvent.latest(
                .requested, resourceKind: .sandbox, resourceID: sandbox.id!, on: app.db)
            #expect(shutdown?.mutation == .shutdown)
        }
    }

    @Test("DELETE without an agent removes the record and appends its terminal event")
    func deleteWithoutAgentRemovesRecord() async throws {
        try await withSandboxTestApp { app, user, _, sandbox, token in
            let sandboxID = try sandbox.requireID()

            // A binding on the sandbox, plus one on a snapshot
            // whose row cascades away with the sandbox and so orphans its own
            // binding (STR-112).
            try await RoleBindingService.grant(
                principalType: .user, principalID: user.id!, role: .admin,
                nodeType: .sandbox, nodeID: sandboxID, createdBy: user.id!, on: app.db)
            let snapshot = SandboxSnapshot(
                name: "snap", sandboxID: sandboxID, projectID: sandbox.$project.id,
                environment: sandbox.environment, agentId: nil, createdByID: user.id!)
            try await snapshot.save(on: app.db)
            let snapshotID = try snapshot.requireID()
            try await RoleBindingService.grant(
                principalType: .user, principalID: user.id!, role: .admin,
                nodeType: .sandboxSnapshot, nodeID: snapshotID, createdBy: user.id!, on: app.db)

            var mutationId: UUID?
            try await app.test(.DELETE, "/api/sandboxes/\(sandboxID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
                mutationId = try res.content.decode(AcceptedSandbox.self).mutationId
            }

            try await self.pollSandboxRemoved(sandboxID, on: app.db)
            let gone = try await Sandbox.find(sandboxID, on: app.db)
            #expect(gone == nil)

            // The reap's terminal event is what lets the façade answer a delete
            // after the row it names is gone (STR-147).
            try await app.test(.GET, "/api/operations/\(mutationId!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let operation = try res.content.decode(OperationResponse.self)
                #expect(operation.status == .succeeded)
                #expect(operation.kind == .delete)
            }

            let sandboxBindings = try await RoleBinding.query(on: app.db)
                .filter(\.$nodeType == IAMNodeType.sandbox.rawValue)
                .filter(\.$nodeID == sandboxID)
                .count()
            #expect(sandboxBindings == 0)
            let snapshotBindings = try await RoleBinding.query(on: app.db)
                .filter(\.$nodeType == IAMNodeType.sandboxSnapshot.rawValue)
                .filter(\.$nodeID == snapshotID)
                .count()
            #expect(snapshotBindings == 0)
        }
    }

    @Test("GET /api/operations/:id resolves sandbox operations")
    func operationVisibility() async throws {
        try await withSandboxTestApp { app, user, _, sandbox, token in
            let event = try await ResourceEvent.record(
                .boot, resourceKind: .sandbox, resourceID: try sandbox.requireID(),
                actor: .user(try user.requireID()), on: app.db)

            try await app.test(.GET, "/api/operations/\(try event.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let decoded = try res.content.decode(OperationResponse.self)
                #expect(decoded.resourceKind == .sandbox)
                #expect(decoded.resourceId == sandbox.id)
            }
        }
    }

    @Test("GET /api/sandboxes/:id/operations lists newest first and honors limit")
    func listOperationsNewestFirst() async throws {
        try await withSandboxTestApp { app, user, _, sandbox, token in
            let sandboxID = try sandbox.requireID()
            let userID = try user.requireID()
            // Recorded in order and never rewritten: `resource_events` is
            // append-only (its trigger rejects an `UPDATE`), so the insert
            // order is the only way to age one row relative to another.
            _ = try await ResourceEvent.record(
                .boot, resourceKind: .sandbox, resourceID: sandboxID, actor: .user(userID), on: app.db)
            let newer = try await ResourceEvent.record(
                .shutdown, resourceKind: .sandbox, resourceID: sandboxID, actor: .user(userID), on: app.db)

            try await app.test(.GET, "/api/sandboxes/\(sandbox.id!)/operations?limit=1") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let operations = try res.content.decode([OperationResponse].self)
                #expect(operations.count == 1)
                #expect(operations.first?.id == newer.id)
            }

            try await app.test(.GET, "/api/sandboxes/\(sandbox.id!)/operations?limit=abc") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("DELETE /api/projects/:id is rejected (409) while sandboxes exist")
    func projectDeleteBlockedBySandboxes() async throws {
        try await withSandboxTestApp { app, _, project, _, token in
            // The sandboxes table references projects, so without the
            // dependent-resource check this would surface as a raw database
            // constraint failure instead of a deterministic conflict.
            try await app.test(.DELETE, "/api/projects/\(project.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("Environment removal is rejected (409) while sandboxes use it")
    func environmentRemovalBlockedBySandboxes() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, token in
            // Move the sandbox off the default environment so the requests
            // below reach the sandbox guard (the default is unremovable, and
            // no VMs exist to trip the VM guard first).
            sandbox.environment = "staging"
            try await sandbox.save(on: app.db)

            try await app.test(.DELETE, "/api/projects/\(project.id!)/environments/staging") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            struct UpdateProjectRequest: Content {
                let environments: [String]
            }
            try await app.test(.PUT, "/api/projects/\(project.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateProjectRequest(environments: ["development", "production"]))
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    // MARK: - Authorization

    @Test("GET /api/sandboxes/:id is denied (403) when no binding grants read")
    func showDeniedWhenNoPermission() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            let outsider = try await TestDataBuilder(db: app.db).createUser(
                username: "sandbox-outsider", email: "sandbox-outsider@example.com")
            let outsiderToken = try await outsider.generateAPIKey(on: app.db)

            try await app.test(.GET, "/api/sandboxes/\(sandbox.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: outsiderToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    @Test("POST /api/sandboxes with start creates a sandbox that is meant to run")
    func createAndStart() async throws {
        try await withSandboxTestApp { app, _, project, _, token in
            struct Body: Content {
                let name: String
                let image: String
                let projectId: UUID
                let start: Bool
            }
            var accepted: AcceptedSandbox?
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    Body(name: "worker", image: "ghcr.io/acme/worker:v3", projectId: project.id!, start: true))
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedSandbox.self)
            }

            let body = try #require(accepted)
            // One generation covers both, so the client waits only once.
            #expect(body.targetGeneration == 1)
            let sandbox = try #require(await Sandbox.find(body.resource.id!, on: app.db))
            #expect(sandbox.desiredStatus == .running)
            #expect(sandbox.generation == 1)
        }
    }

    @Test("Starting a sandbox while creating it needs the start permission")
    func createAndStartNeedsStartPermission() async throws {
        try await withSandboxTestApp { app, owner, project, _, ownerToken in
            let builder = TestDataBuilder(db: app.db)
            let organizationID = try #require(owner.currentOrganizationId)
            let organization = try #require(await Organization.find(organizationID, on: app.db))
            let creator = try await builder.createUser(username: "creator", email: "creator@example.com")
            try await builder.addUserToOrganization(user: creator, organization: organization)
            creator.currentOrganizationId = organizationID
            try await creator.save(on: app.db)
            // Through the API, which also compiles the role into the policy set.
            app.acceptsOlderRules = true
            var createdRole: RoleController.RoleDTO?
            try await app.test(.POST, "/api/iam/roles") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: ownerToken)
                try req.content.encode(
                    RoleController.CreateRoleRequest(
                        name: "sandbox-creator", description: nil, ownerType: .project, ownerId: project.id!,
                        actions: ["project:read", "sandbox:create"], cedarText: nil, id: nil))
            } afterResponse: { res in
                #expect(res.status == .created)
                createdRole = try res.content.decode(RoleController.RoleDTO.self)
            }
            let roleID = try #require(createdRole).id
            try await RoleBindingService.grant(
                principalType: .user, principalID: creator.requireID(), roleID: roleID,
                nodeType: .project, nodeID: project.requireID(), createdBy: nil, on: app.db)
            let token = try await creator.generateAPIKey(on: app.db)

            struct Body: Content {
                let name: String
                let image: String
                let projectId: UUID
                let start: Bool
            }
            for (start, expected) in [(true, HTTPStatus.forbidden), (false, .accepted)] {
                try await app.test(.POST, "/api/sandboxes") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        Body(
                            name: "worker-\(start)", image: "ghcr.io/acme/worker:v3", projectId: project.id!,
                            start: start))
                } afterResponse: { res in
                    #expect(res.status == expected)
                }
            }
            let created = try await Sandbox.query(on: app.db).filter(\.$name ~~ ["worker-true", "worker-false"]).all()
            #expect(created.map(\.name) == ["worker-false"])
        }
    }

    @Test("POST /api/sandboxes/:id/start is denied (403) when no binding grants start")
    func startDeniedWhenNoPermission() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            let outsider = try await TestDataBuilder(db: app.db).createUser(
                username: "sandbox-outsider2", email: "sandbox-outsider2@example.com")
            let outsiderToken = try await outsider.generateAPIKey(on: app.db)

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!)/start") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: outsiderToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    @Test("GET /api/sandboxes/:id succeeds and carries the sandbox shape")
    func showAllowedWhenPermitted() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            try await app.test(.GET, "/api/sandboxes/\(sandbox.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let detail = try res.content.decode(SandboxDetailResponse.self)
                #expect(detail.image == "ghcr.io/acme/worker:v1")
                #expect(detail.status == .stopped)
            }
        }
    }

    // MARK: - Desired-state sync assembly

    @Test("the desired-state assembly carries the agent's sandboxes")
    func assemblyIncludesSandboxes() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            let agentId = try await self.registerAgent(app: app, sandbox: sandbox)

            sandbox.setFixtureDesiredStatus(.running)
            try await sandbox.save(on: app.db)

            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)
            #expect(message.sandboxes.values.count == 1)
            let entry = try #require(message.sandboxes.values.first)
            #expect(entry.sandboxID == sandbox.id?.uuidString)
            #expect(entry.desiredStatus == .running)
            #expect(entry.generation == sandbox.generation)
            #expect(entry.spec.image == "ghcr.io/acme/worker:v1")
            #expect(entry.spec.cpus == 1)
            #expect(!entry.hasRegistryCredential)
        }
    }

    // MARK: - NIC + IPAM integration (issue #416)

    /// A network in the sandbox's project (`192.168.1.0/24`, gateway `.1`,
    /// v4-only), created on first use. Nothing provisions one with a project
    /// (issue #765), so a sandbox only gets a NIC when the caller names one.
    /// A ready, fork-eligible checkpoint of `source`: current guest control
    /// protocol, current fork layout, pinned to `agentId`. Tests that probe a
    /// single gate override the one field they are about.
    private func readySnapshot(
        named name: String, source: Sandbox, project: Project, user: User, agentId: String?,
        on db: any Database
    ) async throws -> SandboxSnapshot {
        let snapshot = SandboxSnapshot(
            name: name,
            sandboxID: source.id!,
            projectID: project.id!,
            environment: source.environment,
            agentId: agentId,
            createdByID: user.id!)
        snapshot.status = .ready
        snapshot.architecture = CPUArchitecture.current.protocolValue
        snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
        snapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
        try await snapshot.save(on: db)
        return snapshot
    }

    private func projectNetwork(project: Project, on db: any Database) async throws -> LogicalNetwork {
        if let existing = try await LogicalNetwork.query(on: db)
            .filter(\.$project.$id == project.requireID())
            .filter(\.$name == "default")
            .first()
        {
            return existing
        }
        return try await TestDataBuilder(db: db).createNetwork(name: "default", project: project)
    }

    @Test("Creating a sandbox on a named network allocates one NIC with an IPv4 address")
    func createAllocatesNIC() async throws {
        try await withSandboxTestApp { app, _, project, _, token in
            let network = try await self.projectNetwork(project: project, on: app.db)

            var accepted: AcceptedSandbox?
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "netbox",
                    "image": "ghcr.io/acme/worker:v3",
                    "projectId": project.id!.uuidString,
                    "networkId": try network.requireID().uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedSandbox.self)
            }

            let sandboxID = try #require(accepted?.resource.id)
            let interfaces = try await SandboxNetworkInterface.query(on: app.db)
                .filter(\.$sandbox.$id == sandboxID)
                .with(\.$addresses)
                .all()
            #expect(interfaces.count == 1)
            let nic = try #require(interfaces.first)
            #expect(nic.logicalNetworkID == network.id)
            #expect(nic.deviceName == "net0")
            #expect(nic.macAddress.hasPrefix("02:"))
            #expect(MACAddress(allocated: nic.macAddress) != nil)

            let v4 = try #require(nic.ipv4Address)
            #expect(v4.address == "192.168.1.2")  // .1 is the gateway
            #expect(v4.gateway == "192.168.1.1")
            #expect(v4.prefixLength == 24)
        }
    }

    @Test("Naming no network creates the sandbox with no NIC at all")
    func createWithoutNetworkAttachesNoNIC() async throws {
        try await withSandboxTestApp { app, _, project, _, token in
            // Sandbox guest networking does not exist yet, so a sandbox in a
            // project with no network — or one whose caller named none — is
            // created without a NIC rather than refused (issue #765). No
            // phantom address is reserved.
            var accepted: AcceptedSandbox?
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "netless",
                    "image": "ghcr.io/acme/worker:v3",
                    "projectId": project.id!.uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedSandbox.self)
            }

            let sandboxID = try #require(accepted?.resource.id)
            let interfaces = try await SandboxNetworkInterface.query(on: app.db)
                .filter(\.$sandbox.$id == sandboxID)
                .all()
            #expect(interfaces.isEmpty)
        }
    }

    @Test("IPAM's used set unions VM and sandbox addresses on the same network")
    func ipamUnionsVMAndSandboxAddresses() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, _ in
            let network = try await self.projectNetwork(project: project, on: app.db)

            // A VM holds .2 and a sandbox holds .3 on the same network. The next
            // allocation must skip both — proving the used set unions the two
            // address tables.
            let vm = try await TestDataBuilder(db: app.db).createVM(name: "peer-vm", project: project)
            let vmNIC = VMNetworkInterface(
                vmID: try vm.requireID(), logicalNetworkID: try network.requireID(),
                macAddress: MACAllocator.generateCandidate().description)
            try await vmNIC.save(on: app.db)
            try await VMInterfaceAddress(
                interfaceID: try vmNIC.requireID(), logicalNetworkID: try network.requireID(), family: .ipv4,
                address: "192.168.1.2", prefixLength: 24, gateway: network.gateway
            ).save(on: app.db)

            let sbNIC = SandboxNetworkInterface(
                sandboxID: try sandbox.requireID(), logicalNetworkID: try network.requireID(),
                macAddress: MACAllocator.generateCandidate().description)
            try await sbNIC.save(on: app.db)
            try await SandboxInterfaceAddress(
                interfaceID: try sbNIC.requireID(), logicalNetworkID: try network.requireID(), family: .ipv4,
                address: "192.168.1.3", prefixLength: 24, gateway: network.gateway
            ).save(on: app.db)

            let allocation = try await app.db.transaction { transaction in
                try await IPAMService.allocateIP(for: network, on: transaction)
            }
            #expect(allocation?.ipAddress == "192.168.1.4")
        }
    }

    @Test("the desired-state assembly puts a NIC on the wire for a sandbox-networking agent")
    func assemblyCarriesNICSpecForCapableAgent() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, _ in
            let network = try await self.projectNetwork(project: project, on: app.db)
            let agentId = try await self.registerAgent(
                app: app, sandbox: sandbox, sandboxCapable: true, sandboxNetworkingCapable: true)

            // Attach a NIC with an allocated address directly.
            let nic = SandboxNetworkInterface(
                sandboxID: try sandbox.requireID(), logicalNetworkID: try network.requireID(),
                macAddress: "00:0c:29:ab:cd:ef")
            try await nic.save(on: app.db)
            try await SandboxInterfaceAddress(
                interfaceID: try nic.requireID(), logicalNetworkID: try network.requireID(), family: .ipv4,
                address: "192.168.1.7", prefixLength: 24, gateway: network.gateway
            ).save(on: app.db)

            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)
            let entry = try #require(message.sandboxes.values.first)
            try #require(entry.spec.hasNetwork)
            let spec = entry.spec.network
            #expect(spec.macAddress == "00:0c:29:ab:cd:ef")
            #expect(spec.ipAddress == "192.168.1.7")
            #expect(spec.network == network.name)

            // The sandbox's network is realized on its host too.
            #expect(message.networks.values.contains { $0.name == network.name })
        }
    }

    /// The upgrade hazard STR-103 exists for. Sandbox NICs have been allocated
    /// control-plane-side since #416 while never reaching the wire, so a
    /// control plane that shipped them to every agent at once would hand a NIC
    /// to hosts whose guest image predates the config drive's `network` block —
    /// failing every sandbox create there, permanently.
    @Test("the assembly withholds the NIC from an agent that does not advertise sandbox networking")
    func assemblyWithholdsNICFromIncapableAgent() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, _ in
            let network = try await self.projectNetwork(project: project, on: app.db)
            let agentId = try await self.registerAgent(
                app: app, sandbox: sandbox, sandboxCapable: true, sandboxNetworkingCapable: nil)

            let nic = SandboxNetworkInterface(
                sandboxID: try sandbox.requireID(), logicalNetworkID: try network.requireID(),
                macAddress: "00:0c:29:ab:cd:ee")
            try await nic.save(on: app.db)
            try await SandboxInterfaceAddress(
                interfaceID: try nic.requireID(), logicalNetworkID: try network.requireID(), family: .ipv4,
                address: "192.168.1.8", prefixLength: 24, gateway: network.gateway
            ).save(on: app.db)

            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)
            let entry = try #require(message.sandboxes.values.first)
            #expect(!entry.spec.hasNetwork)
            // The sandbox itself is still desired state; only its NIC is held back.
            #expect(entry.sandboxID == sandbox.id?.uuidString)
        }
    }

    @Test("A freshly created sandbox converges with the NIC its create reserved")
    func createdSandboxWireSpecCarriesItsNetwork() async throws {
        try await withSandboxTestApp { app, _, project, _, token in
            let network = try await self.projectNetwork(project: project, on: app.db)
            var accepted: AcceptedSandbox?
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "bootable",
                    "image": "ghcr.io/acme/worker:v3",
                    "projectId": project.id!.uuidString,
                    "networkId": try network.requireID().uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedSandbox.self)
            }
            let sandboxID = try #require(accepted?.resource.id)
            // Drain the background placement attempt (it fails — no
            // sandbox-capable agent is registered yet) so its save cannot race
            // the manual placement below.
            try await self.pollSandboxDegraded(sandboxID, on: app.db)
            let created = try #require(await Sandbox.find(sandboxID, on: app.db))
            let agentId = try await self.registerAgent(
                app: app, sandbox: created, sandboxCapable: true, sandboxNetworkingCapable: true)

            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)
            let entry = try #require(message.sandboxes.values.first { $0.sandboxID == sandboxID.uuidString })
            try #require(entry.spec.hasNetwork)
            let spec = entry.spec.network

            let nic = try #require(
                await SandboxNetworkInterface.query(on: app.db)
                    .filter(\.$sandbox.$id == sandboxID)
                    .with(\.$addresses)
                    .first())
            #expect(spec.ipAddress == nic.ipv4Address?.address)
            // The default group the create transaction attached rides with it,
            // so the port is filtered from the moment it exists (STR-102).
            #expect(spec.hasSecurityGroupIds && !spec.securityGroupIds.values.isEmpty)
        }
    }

    /// Both sides of the seam: the per-agent gate is the outermost check, and
    /// the mapping underneath it carries the security-group ids — otherwise a
    /// sandbox port would come up unmanaged, the one outcome STR-102 prevents.
    @Test("Security-group ids reach a sandbox NIC's wire spec, and the per-agent gate still withholds it")
    func sandboxNICSpecCarriesSecurityGroups() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, _ in
            let network = try await self.projectNetwork(project: project, on: app.db)
            let nic = SandboxNetworkInterface(
                sandboxID: try sandbox.requireID(), logicalNetworkID: try network.requireID(),
                macAddress: "00:0c:29:ab:cd:11")
            try await nic.save(on: app.db)
            try await SandboxInterfaceAddress(
                interfaceID: try nic.requireID(), logicalNetworkID: try network.requireID(), family: .ipv4,
                address: "192.168.1.9", prefixLength: 24, gateway: network.gateway
            ).save(on: app.db)
            try await nic.$addresses.load(on: app.db)

            let groupIDs = [UUID(), UUID()]
            // The gate is the outermost check: ids or no ids.
            #expect(
                SandboxSpecBuilder.networkSpec(
                    from: nic, network: network, securityGroupIds: groupIDs,
                    agentRealizesSandboxNICs: false) == nil)

            let spec = try #require(
                SandboxSpecBuilder.networkSpec(
                    from: nic, network: network, securityGroupIds: groupIDs,
                    agentRealizesSandboxNICs: true))
            #expect(spec.securityGroupIds.values == groupIDs.map(\.uuidString))
            #expect(spec.macAddress == nic.macAddress)
            #expect(spec.ipAddress == "192.168.1.9")
            // Nil stays nil: "unmanaged", never "no groups".
            #expect(
                SandboxSpecBuilder.networkSpec(
                    from: nic, network: network, agentRealizesSandboxNICs: true)?.hasSecurityGroupIds == false)
        }
    }

    @Test("A sandbox's NIC response carries its network, addresses and groups")
    func sandboxDetailReportsNIC() async throws {
        try await withSandboxTestApp { app, _, project, _, token in
            let network = try await self.projectNetwork(project: project, on: app.db)
            var accepted: AcceptedSandbox?
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "nic-detail",
                    "image": "ghcr.io/acme/worker:v3",
                    "projectId": project.id!.uuidString,
                    "networkId": try network.requireID().uuidString,
                ])
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedSandbox.self)
            }
            let sandboxID = try #require(accepted?.resource.id)
            try await self.pollSandboxDegraded(sandboxID, on: app.db)

            try await app.test(.GET, "/api/sandboxes/\(sandboxID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let detail = try res.content.decode(SandboxDetailResponse.self)
                let reported = try #require(detail.networkInterfaces.first)
                #expect(reported.networkId == (try network.requireID()))
                #expect(reported.network == network.name)
                #expect(reported.deviceName == "net0")
                #expect(reported.addresses.contains { $0.family == "ipv4" })
                // Create attached the project's default group, so this is
                // exactly one id — and non-nil, which is the load-bearing half:
                // nil would mean the handler forgot to eager-load membership.
                let ids = try #require(reported.securityGroupIds)
                #expect(ids.count == 1)
                #expect(detail.securityGroupIds == ids)
            }
        }
    }

    /// The flat `securityGroupIds` and the `networkInterfaces` list must agree
    /// about which interface is the sandbox's first. They are derived from one
    /// ordering, but nothing in the types enforces it, and v1's single NIC hides
    /// a disagreement — so pin it against a second interface whose insertion
    /// order is the reverse of its device name.
    @Test("The flat security-group ids come from the same NIC the list orders first")
    func sandboxDetailFlatIDsMatchFirstOrderedNIC() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, _ in
            let network = try await self.projectNetwork(project: project, on: app.db)
            let defaultGroup = try await SecurityGroupService.ensureDefaultGroup(
                projectID: try project.requireID(), on: app.db)
            let other = SecurityGroup(
                projectID: try project.requireID(), name: "sbx-second", description: nil)
            try await other.save(on: app.db)

            // Saved net1 first, so insertion order and device-name order differ.
            for (deviceName, group) in [("net1", other), ("net0", defaultGroup)] {
                let nic = SandboxNetworkInterface(
                    sandboxID: try sandbox.requireID(), logicalNetworkID: try network.requireID(),
                    macAddress: MACAllocator.generateCandidate().description, deviceName: deviceName)
                try await nic.save(on: app.db)
                try await SandboxInterfaceSecurityGroup(
                    interfaceID: try nic.requireID(), securityGroupID: try group.requireID()
                ).save(on: app.db)
            }

            try await sandbox.$networkInterfaces.load(on: app.db)
            for interface in sandbox.networkInterfaces {
                try await interface.$securityGroupMemberships.load(on: app.db)
            }
            let detail = SandboxDetailResponse(from: sandbox)
            #expect(detail.networkInterfaces.map(\.deviceName) == ["net0", "net1"])
            #expect(detail.securityGroupIds == [try defaultGroup.requireID()])
            #expect(detail.securityGroupIds == detail.networkInterfaces.first?.securityGroupIds)
        }
    }

    @Test("The values of environment variables are for callers who may run commands in the sandbox")
    func environmentValues() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, token in
            sandbox.env = ["API_TOKEN": "hunter2", "MODE": "fast"]
            try await sandbox.save(on: app.db)
            let builder = TestDataBuilder(db: app.db)
            let viewer = try await builder.createUser(username: "viewer", email: "viewer@example.com")
            try await RoleBinding(
                principalType: .user, principalID: viewer.requireID(), role: .viewer,
                nodeType: .project, nodeID: project.requireID()
            ).save(on: app.db)
            let viewerToken = try await viewer.generateAPIKey(on: app.db)

            for (caller, env, hidden) in [
                (token, sandbox.env, false), (viewerToken, ["API_TOKEN": "", "MODE": ""], true),
            ] {
                let auth: HTTPHeaders = ["Authorization": "Bearer \(caller)"]
                let shown = try await app.sendRequest(
                    .GET, "/api/sandboxes/\(sandbox.requireID())", headers: auth
                ).content.decode(SandboxDetailResponse.self)
                let listed = try await app.sendRequest(
                    .GET, "/api/sandboxes", headers: auth
                ).content.decode(PagedResponse<SandboxDetailResponse>.self).items
                #expect(listed.count == 1)
                for response in [shown] + listed {
                    #expect(response.env == env)
                    #expect(response.envValuesHidden == hidden)
                }
            }

            // Its creator gets them back too, though the answer to a create is
            // written before anyone else can see the sandbox.
            let created = try await app.sendRequest(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: UUID().uuidString)
                req.headers.contentType = .json
                req.body = ByteBuffer(
                    string: """
                        {"name": "with-env", "projectId": "\(try project.requireID())",
                         "image": "ghcr.io/acme/worker:v1", "env": {"A": "b"}}
                        """)
            }
            #expect(created.status == .accepted)
            #expect(try created.content.decode(AcceptedSandbox.self).resource.env == ["A": "b"])
        }
    }

    @Test("A replayed sandbox delete never discloses the deleted sandbox environment")
    func cachedDeletedEnvironment() async throws {
        try await withSandboxTestApp { app, user, _, sandbox, token in
            sandbox.env = ["SECRET": "fixture-secret"]
            try await sandbox.save(on: app.db)
            let id = try sandbox.requireID()
            let key = UUID().uuidString
            func delete(as caller: String) async throws -> TestingHTTPResponse {
                try await app.sendRequest(.DELETE, "/api/sandboxes/\(id)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: caller)
                    req.headers.replaceOrAdd(name: "Idempotency-Key", value: key)
                }
            }
            let response = try await delete(as: token)
            #expect(response.status == .accepted)
            let first = try response.content.decode(AcceptedSandbox.self)
            #expect(first.resource.env == sandbox.env)
            try await self.pollSandboxRemoved(id, on: app.db)

            // Simulate a cached response written before the redaction flag.
            let claim = try #require(try await IdempotencyKey.query(on: app.db).filter(\.$key == key).first())
            let cached = try #require(claim.responseBody)
            var envelope = try #require(JSONSerialization.jsonObject(with: cached) as? [String: Any])
            var resource = try #require(envelope["resource"] as? [String: Any])
            resource.removeValue(forKey: "envValuesHidden")
            envelope["resource"] = resource
            claim.responseBody = try JSONSerialization.data(withJSONObject: envelope)
            try await claim.save(on: app.db)

            // A different credential of the same principal is still scoped
            // to this idempotency key, but cannot execute in the sandbox.
            let restricted = try await user.generateAPIKey(
                on: app.db,
                restriction: CredentialRestriction(storedActions: ["sandbox:read"], nodeType: nil, nodeID: nil))
            for caller in [restricted, token] {
                let replay = try await delete(as: caller)
                #expect(replay.status == .accepted)
                let second = try replay.content.decode(AcceptedSandbox.self)
                #expect(second.mutationId == first.mutationId)
                #expect(second.targetGeneration == first.targetGeneration)
                #expect(second.resource.id == first.resource.id)
                #expect(second.resource.env == ["SECRET": ""])
                #expect(second.resource.envValuesHidden)
                #expect(!replay.body.string.contains("fixture-secret"))
            }
        }
    }

    @Test("Deleting a sandbox cascades its NIC and address rows")
    func deleteCascadesNIC() async throws {
        try await withSandboxTestApp { app, _, project, _, token in
            let network = try await self.projectNetwork(project: project, on: app.db)
            var accepted: AcceptedSandbox?
            try await app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "name": "doomed",
                    "image": "ghcr.io/acme/worker:v3",
                    "projectId": project.id!.uuidString,
                    "networkId": try network.requireID().uuidString,
                ])
            } afterResponse: { res in
                accepted = try res.content.decode(AcceptedSandbox.self)
            }
            let sandboxID = try #require(accepted?.resource.id)

            // Sanity: rows exist before deletion.
            let nicIDs = try await SandboxNetworkInterface.query(on: app.db)
                .filter(\.$sandbox.$id == sandboxID).all().map { try $0.requireID() }
            #expect(nicIDs.count == 1)

            let sandbox = try #require(await Sandbox.find(sandboxID, on: app.db))
            try await sandbox.delete(on: app.db)

            let remainingNICs = try await SandboxNetworkInterface.query(on: app.db)
                .filter(\.$sandbox.$id == sandboxID).count()
            #expect(remainingNICs == 0)
            let remainingAddresses = try await SandboxInterfaceAddress.query(on: app.db)
                .filter(\.$interface.$id ~~ nicIDs).count()
            #expect(remainingAddresses == 0)
        }
    }

    // MARK: - Observed-state reports

    @Test("A converged observation completes the pending boot operation")
    func observedRunningCompletesBoot() async throws {
        try await withSandboxTestApp { app, user, _, sandbox, _ in
            let agentId = try await self.registerAgent(app: app, sandbox: sandbox)

            sandbox.setFixtureDesiredStatus(.running)
            sandbox.extendConvergenceDeadline(by: 600)
            try await sandbox.save(on: app.db)

            let envelope = try self.report(
                agentId: agentId,
                sandboxes: [
                    ObservedSandboxState(
                        sandboxId: sandbox.id!, status: .running,
                        observedGeneration: sandbox.generation)
                ])
            await app.agentService.applyObservedStateReport(envelope, fromAgentKey: agentKey("sandbox-agent"))

            let refreshed = try #require(await Sandbox.find(sandbox.id, on: app.db))
            #expect(refreshed.status == .running)
            #expect(refreshed.observedGeneration == sandbox.generation)
            #expect(refreshed.conditions.converged)
            // Converged means nothing is outstanding, so there is no deadline
            // left for the stuck-convergence sweep to judge.
            #expect(refreshed.convergenceDeadline == nil)
        }
    }

    @Test("An exited observation satisfies desired running and records the exit code")
    func observedExitedSatisfiesRunning() async throws {
        try await withSandboxTestApp { app, user, _, sandbox, _ in
            let agentId = try await self.registerAgent(app: app, sandbox: sandbox)

            sandbox.setFixtureDesiredStatus(.running)
            try await sandbox.save(on: app.db)

            let envelope = try self.report(
                agentId: agentId,
                sandboxes: [
                    ObservedSandboxState(
                        sandboxId: sandbox.id!, status: .exited,
                        observedGeneration: sandbox.generation, exitCode: 0)
                ])
            await app.agentService.applyObservedStateReport(envelope, fromAgentKey: agentKey("sandbox-agent"))

            let refreshed = try #require(await Sandbox.find(sandbox.id, on: app.db))
            #expect(refreshed.status == .exited)
            #expect(refreshed.exitCode == 0)
            #expect(refreshed.conditions.converged)
        }
    }

    @Test("A failed convergence at the current generation degrades the sandbox and reverts desired")
    func observedFailureDegradesSandbox() async throws {
        try await withSandboxTestApp { app, user, _, sandbox, _ in
            let agentId = try await self.registerAgent(app: app, sandbox: sandbox)

            sandbox.setFixtureDesiredStatus(.running)
            sandbox.extendConvergenceDeadline(by: 600)
            try await sandbox.save(on: app.db)
            let generation = sandbox.generation
            _ = try await ResourceEvent.record(
                .boot, resourceKind: .sandbox, resourceID: sandbox.id!,
                actor: .user(user.id!), on: app.db)

            let envelope = try self.report(
                agentId: agentId,
                sandboxes: [
                    ObservedSandboxState(
                        sandboxId: sandbox.id!, status: .stopped,
                        observedGeneration: 0,
                        lastError: "image pull failed",
                        failedGeneration: generation)
                ])
            await app.agentService.applyObservedStateReport(envelope, fromAgentKey: agentKey("sandbox-agent"))

            let refreshed = try #require(await Sandbox.find(sandbox.id, on: app.db))
            let degraded = try #require(refreshed.conditions.degraded)
            #expect(degraded.reason == "image pull failed")
            #expect(degraded.sinceGeneration == generation)
            #expect(refreshed.desiredStatus == .stopped)
            #expect(refreshed.convergenceDeadline == nil)
        }
    }

    @Test("A sandbox that goes into error is counted once, by what noticed it")
    func enteringErrorIsCounted() async throws {
        try await withSandboxTestApp { app, user, _, sandbox, _ in
            let id = try sandbox.requireID()
            let metrics = TestMetrics()
            func errors(_ reason: String) -> Int64 {
                (try? metrics.expectCounter("strato_sandbox_errors_total", [("reason", reason)]))?.totalValue ?? 0
            }
            // Called directly: a report travels through a queue that leaves
            // this test's metrics behind.
            let applier = ObservedStateApplier(app: app)

            sandbox.setFixtureDesiredStatus(.running)
            sandbox.extendConvergenceDeadline(by: 600)
            try await sandbox.save(on: app.db)
            _ = try await ResourceEvent.record(
                .create, resourceKind: .sandbox, resourceID: id, actor: .user(user.id!), on: app.db)
            let failure = ObservedSandboxState(
                sandboxId: id, status: .unknown, observedGeneration: 0, lastError: "image pull failed",
                failedGeneration: sandbox.generation)
            try await withMetricsFactory(metrics) {
                // The agent repeats itself with every report.
                for _ in 0..<2 {
                    try await applier.applyObservedSandboxState(
                        sandbox: try #require(await Sandbox.find(id, on: app.db)), observed: failure,
                        at: .testing(Date()), on: app.db)
                }
            }
            #expect(try await Sandbox.find(id, on: app.db)?.status == .error)
            #expect(errors("convergence_failed") == 1)

            let recovered = try #require(await Sandbox.find(id, on: app.db))
            recovered.setStatus(.running)
            recovered.observedGeneration = recovered.generation
            try await recovered.save(on: app.db)
            try await withMetricsFactory(metrics) {
                for _ in 0..<2 {
                    try await applier.handleReportedSandboxAbsence(
                        sandbox: try #require(await Sandbox.find(id, on: app.db)), agentId: UUID().uuidString,
                        at: .testing(Date()), on: app.db)
                }
            }
            #expect(try await Sandbox.find(id, on: app.db)?.status == .error)
            #expect(errors("reconciliation") == 1)
            #expect(errors("convergence_failed") == 1)
        }
    }

    @Test("An error that newer desired state overtook is not counted")
    func overtakenErrorIsNotCounted() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            sandbox.setFixtureDesiredStatus(.running)
            try await sandbox.save(on: app.db)
            let stale = try #require(await Sandbox.find(sandbox.id, on: app.db))
            sandbox.generation += 1
            try await sandbox.save(on: app.db)

            let metrics = TestMetrics()
            func errors() -> Int64 {
                (try? metrics.expectCounter("strato_sandbox_errors_total", [("reason", "mutation_failed")]))?
                    .totalValue ?? 0
            }
            try await withMetricsFactory(metrics) {
                let overtaken = try await ResourceConvergence.recordFailure(
                    stale, mutation: .create, reason: "no agent took it", telemetryReason: "mutation_failed",
                    on: app.db)
                #expect(overtaken == .superseded(actualGeneration: sandbox.generation))
                #expect(errors() == 0)

                let current = try await ResourceConvergence.recordFailure(
                    sandbox, mutation: .create, reason: "no agent took it", telemetryReason: "mutation_failed",
                    on: app.db)
                #expect(current == .recorded)
                #expect(errors() == 1)
            }
        }
    }

    @Test("Absence from the report confirms a pending deletion and removes the row")
    func absenceConfirmsDeletion() async throws {
        try await withSandboxTestApp { app, user, _, sandbox, _ in
            let agentId = try await self.registerAgent(app: app, sandbox: sandbox)

            try await ResourceFinalizerService.stampForDeletion(sandbox, on: app.db)
            sandbox.setFixtureDesiredStatus(.absent)
            try await sandbox.save(on: app.db)
            let request = try await ResourceEvent.record(
                .delete, resourceKind: .sandbox, resourceID: sandbox.id!,
                actor: .user(user.id!), on: app.db)

            // A binding on the sandbox, plus one on a snapshot
            // whose row cascades away with the sandbox: bindings have no FK to
            // either, so the confirmed deletion has to drop both (STR-112) —
            // and the snapshot's only if the revoke reads it before the delete.
            try await RoleBindingService.grant(
                principalType: .user, principalID: user.id!, role: .admin,
                nodeType: .sandbox, nodeID: sandbox.id!, createdBy: user.id!, on: app.db)
            let snapshot = SandboxSnapshot(
                name: "snap", sandboxID: sandbox.id!, projectID: sandbox.$project.id,
                environment: sandbox.environment, agentId: agentId, createdByID: user.id!)
            try await snapshot.save(on: app.db)
            let snapshotID = try snapshot.requireID()
            try await RoleBindingService.grant(
                principalType: .user, principalID: user.id!, role: .admin,
                nodeType: .sandboxSnapshot, nodeID: snapshotID, createdBy: user.id!, on: app.db)

            let envelope = try self.report(agentId: agentId, sandboxes: [])
            await app.agentService.applyObservedStateReport(envelope, fromAgentKey: agentKey("sandbox-agent"))

            let gone = try await Sandbox.find(sandbox.id, on: app.db)
            #expect(gone == nil)

            // The reap appended the terminal event the operations façade — and
            // any client polling a delete — reads as "done" (STR-147).
            let terminal = try #require(
                await ResourceEvent.latest(
                    .completed, resourceKind: .sandbox, resourceID: sandbox.id!, on: app.db))
            #expect(terminal.mutation == .delete)
            #expect(terminal.id != request.id)

            let bindings = try await RoleBinding.query(on: app.db)
                .filter(\.$nodeType == IAMNodeType.sandbox.rawValue)
                .filter(\.$nodeID == sandbox.id!)
                .count()
            #expect(bindings == 0)
            let snapshotBindings = try await RoleBinding.query(on: app.db)
                .filter(\.$nodeType == IAMNodeType.sandboxSnapshot.rawValue)
                .filter(\.$nodeID == snapshotID)
                .count()
            #expect(snapshotBindings == 0)
        }
    }

    @Test("Absence does not escalate a never-confirmed sandbox")
    func absenceToleratesUnconfirmedCreate() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            let agentId = try await self.registerAgent(app: app, sandbox: sandbox)

            // Mid-create: desired stopped at generation 1, never confirmed.
            sandbox.setFixtureDesiredStatus(.stopped)
            try await sandbox.save(on: app.db)

            let envelope = try self.report(agentId: agentId, sandboxes: [])
            await app.agentService.applyObservedStateReport(envelope, fromAgentKey: agentKey("sandbox-agent"))

            let refreshed = try #require(await Sandbox.find(sandbox.id, on: app.db))
            #expect(refreshed.status == .stopped)
        }
    }

    @Test("Absence escalates an established sandbox to error")
    func absenceEscalatesEstablishedSandbox() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            let agentId = try await self.registerAgent(app: app, sandbox: sandbox)

            sandbox.setFixtureDesiredStatus(.running)
            sandbox.setStatus(.running)
            sandbox.observedGeneration = sandbox.generation
            try await sandbox.save(on: app.db)

            let envelope = try self.report(agentId: agentId, sandboxes: [])
            await app.agentService.applyObservedStateReport(envelope, fromAgentKey: agentKey("sandbox-agent"))

            let refreshed = try #require(await Sandbox.find(sandbox.id, on: app.db))
            #expect(refreshed.status == .error)
        }
    }

    // MARK: - Stuck-convergence sweep

    /// The stuck-*operation* sweep this section used to exercise — failing a
    /// row past its per-kind budget, and erroring a transitional sandbox with
    /// no pending row — went with the table (STR-152). The deadline every
    /// accepted mutation stamps says the same thing without a cluster lock.
    @Test("A timed-out sandbox delete keeps converging on absent instead of resurrecting it")
    func sweepLeavesStuckDeleteConvergingOnAbsent() async throws {
        try await withSandboxTestApp { app, user, _, sandbox, _ in
            let agentId = try await self.registerAgent(app: app, sandbox: sandbox)

            // A delete leaves `status` non-transitional: the user deleted a
            // running sandbox and the agent has not reported the absence yet.
            sandbox.setStatus(.running)
            sandbox.setFixtureDesiredStatus(.absent)
            sandbox.convergenceDeadline = Date(timeIntervalSinceNow: -100)
            try await sandbox.save(on: app.db)
            _ = try await ResourceEvent.record(
                .delete, resourceKind: .sandbox, resourceID: try sandbox.requireID(),
                actor: .user(try user.requireID()), on: app.db)

            await app.agentMaintenance.sweepStuckConvergence()

            // The timeout must not abandon the deletion (issue #734) — a live
            // desired state would have the agent recreate a blank sandbox.
            let refreshed = try #require(await Sandbox.find(sandbox.id, on: app.db))
            #expect(refreshed.conditions.degraded?.sinceGeneration == sandbox.generation)
            #expect(refreshed.desiredStatus == .absent)
            #expect(refreshed.generation == sandbox.generation)

            // The agent returns and reports absence: the delete still lands.
            let envelope = try self.report(agentId: agentId, sandboxes: [])
            await app.agentService.applyObservedStateReport(envelope, fromAgentKey: agentKey("sandbox-agent"))

            let gone = try await Sandbox.find(sandbox.id, on: app.db)
            #expect(gone == nil)
        }
    }
    @Test("Durable suspension releases only compute; count and checkpoint storage survive reload")
    func suspensionQuotaPersistence() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, _ in
            sandbox.hypervisorId = UUID().uuidString
            sandbox.status = .running
            sandbox.generation = 4
            sandbox.observedGeneration = 3
            sandbox.desiredStatus = .suspended
            sandbox.suspensionStorageBytes = 100
            try await sandbox.save(on: app.db)
            let evidence = SandboxSuspensionEvidence(
                checkpointId: UUID(), generation: 4,
                storageBytes: 90, vmmDestroyed: true, verified: true)
            let report = ObservedSandboxState(
                sandboxId: try sandbox.requireID(), status: .suspended,
                observedGeneration: 4, suspension: evidence)
            try await app.db.transaction { db in
                _ = try await SandboxSuspensionService.apply(report, to: sandbox, on: db)
            }
            let reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(!reopened.suspensionComputeReserved)
            #expect(reopened.suspensionEvidence == evidence)
            let usage = try await QuotaUsageAggregator.measure(
                QuotaScope(projects: .project(try project.requireID()), environment: nil), on: app.db)
            #expect(usage.vcpus == 0)
            #expect(usage.memoryBytes == 0)
            #expect(usage.sandboxCount == 1)
            #expect(usage.storageBytes == 90)
        }
    }

    @Test("Stale suspension cannot undo newer wake admission")
    func staleSuspensionCannotReleaseWake() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            sandbox.generation = 5
            sandbox.desiredStatus = .running
            sandbox.suspensionStorageBytes = 100
            try await sandbox.save(on: app.db)
            let report = ObservedSandboxState(
                sandboxId: try sandbox.requireID(), status: .suspended,
                observedGeneration: 4,
                suspension: SandboxSuspensionEvidence(
                    checkpointId: UUID(), generation: 4,
                    storageBytes: 90, vmmDestroyed: true, verified: true))
            try await app.db.transaction { db in
                _ = try await SandboxSuspensionService.apply(report, to: sandbox, on: db)
            }
            let reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(reopened.suspensionComputeReserved)
            #expect(reopened.suspensionStorageBytes == 100)
        }
    }

    @Test("Concurrent wakes cannot overbook a shared quota")
    func concurrentSuspensionWakeAdmission() async throws {
        try await withSandboxTestApp { app, _, project, first, _ in
            let builder = TestDataBuilder(db: app.db)
            let second = try await builder.createSandbox(name: "second", project: project)
            for sandbox in [first, second] {
                sandbox.status = .suspended
                sandbox.desiredStatus = .suspended
                sandbox.suspensionComputeReserved = false
                try await sandbox.save(on: app.db)
            }
            _ = try await builder.createResourceQuota(name: "one CPU", maxVCPUs: 1, project: project)
            let ids = try [first.requireID(), second.requireID()]
            let admitted = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
                for id in ids {
                    group.addTask {
                        do {
                            try await app.db.transaction { db in
                                let sandbox = try #require(try await Sandbox.find(id, on: db))
                                guard try await sandbox.lockAndRefresh(on: db) else { throw Abort(.notFound) }
                                try await SandboxSuspensionService.admitWake(sandbox, on: db)
                                sandbox.setDesiredStatus(.running)
                                try await sandbox.save(on: db)
                            }
                            return true
                        } catch { return false }
                    }
                }
                var count = 0
                for await allowed in group { if allowed { count += 1 } }
                return count
            }
            #expect(admitted == 1)
            let usage = try await QuotaUsageAggregator.measure(
                QuotaScope(projects: .project(try project.requireID()), environment: nil), on: app.db)
            #expect(usage.vcpus == 1)
            #expect(usage.sandboxCount == 2)
        }
    }

    @Test("An opt-in stop refuses missing storage evidence without changing intent")
    func suspensionStopNeedsEstimate() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            sandbox.status = .running
            sandbox.desiredStatus = .running
            try await sandbox.save(on: app.db)
            try await app.testing().test(
                .POST, "/api/sandboxes/\(sandbox.id!)/stop",
                beforeRequest: { req in
                    req.headers.bearerAuthorization = .init(token: token)
                    try req.content.encode(["suspend": true])
                },
                afterResponse: { response in
                    #expect(response.status == .conflict)
                })
            let reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(reopened.desiredStatus == .running)
            #expect(reopened.suspensionComputeReserved)
            #expect(reopened.suspensionStorageBytes == 0)
        }
    }

    @Test("Keyed sandbox exec refuses both wake and session branches before side effects")
    func keyedExecRejectsBeforeWakeOrSessionMint() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            _ = try await self.registerAgent(app: app, sandbox: sandbox)
            struct LeaseCount: Decodable { let count: Int }
            let sql = try #require(app.db as? any SQLDatabase)
            for (status, desiredStatus) in [
                (SandboxStatus.suspended, DesiredSandboxStatus.suspended), (.running, .running),
            ] {
                sandbox.status = status
                sandbox.desiredStatus = desiredStatus
                sandbox.suspensionComputeReserved = false
                try await sandbox.save(on: app.db)
                let generation = sandbox.generation
                let events = try await ResourceEvent.query(on: app.db).count()
                let claims = try await IdempotencyKey.query(on: app.db).count()
                let leases = try await sql.raw("SELECT COUNT(*) AS count FROM sandbox_activity_leases")
                    .first(decoding: LeaseCount.self)?.count
                try await app.testing().test(
                    .POST, "/api/sandboxes/\(sandbox.id!)/exec",
                    beforeRequest: { req in
                        req.headers.bearerAuthorization = .init(token: token)
                        req.headers.replaceOrAdd(name: "Idempotency-Key", value: "sandbox-exec-retry")
                        try req.content.encode(["command": ["true"]])
                    },
                    afterResponse: { response in
                        #expect(response.status == .badRequest)
                        #expect(response.body.string.contains("Idempotency-Key is not supported for this route"))
                    })
                let reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
                #expect(reopened.generation == generation)
                #expect(reopened.desiredStatus == desiredStatus)
                #expect(!reopened.suspensionComputeReserved)
                #expect(try await ResourceEvent.query(on: app.db).count() == events)
                #expect(try await IdempotencyKey.query(on: app.db).count() == claims)
                #expect(
                    try await sql.raw("SELECT COUNT(*) AS count FROM sandbox_activity_leases")
                        .first(decoding: LeaseCount.self)?.count == leases)
            }
        }
    }

    @Test("Exec wakes a suspended guest through a durable mutation without minting a session")
    func suspendedExecStartsQuotaAdmittedWake() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            _ = try await self.registerAgent(app: app, sandbox: sandbox)
            sandbox.status = .suspended
            sandbox.desiredStatus = .suspended
            sandbox.suspensionComputeReserved = false
            try await sandbox.save(on: app.db)
            try await app.testing().test(
                .POST, "/api/sandboxes/\(sandbox.id!)/exec",
                beforeRequest: { req in
                    req.headers.bearerAuthorization = .init(token: token)
                    try req.content.encode(["command": ["true"]])
                },
                afterResponse: { response in
                    #expect(response.status == .accepted)
                    let accepted = try response.content.decode(AcceptedSandbox.self)
                    #expect(accepted.resource.conditions.targetGeneration == accepted.targetGeneration)
                })
            let reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(reopened.suspensionComputeReserved)
            #expect(reopened.desiredStatus == .running)
        }
    }

    @Test("A status-only suspension report cannot claim convergence")
    func suspensionRequiresVerifiedConvergence() async throws {
        try await withSandboxTestApp { _, _, _, sandbox, _ in
            sandbox.status = .suspended
            sandbox.desiredStatus = .suspended
            sandbox.generation = 4
            sandbox.observedGeneration = 4
            #expect(!sandbox.conditions.converged)
            sandbox.suspensionEvidence = SandboxSuspensionEvidence(
                checkpointId: UUID(), generation: 4,
                storageBytes: 90, vmmDestroyed: true, verified: true)
            #expect(!sandbox.conditions.converged)
            sandbox.suspensionComputeReserved = false
            #expect(sandbox.conditions.converged)
            sandbox.failedGeneration = 4
            sandbox.lastError = "restore/load proof failed"
            #expect(!sandbox.conditions.converged)
        }
    }

    @Test("Opt-in stop admits storage before changing desired state")
    func suspensionStopAdmission() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            _ = try await self.registerAgent(app: app, sandbox: sandbox)
            sandbox.status = .running
            sandbox.desiredStatus = .running
            sandbox.observedGeneration = 1
            sandbox.generation = 1
            sandbox.suspensionStorageEstimateBytes = 512
            try await sandbox.save(on: app.db)
            try await app.testing().test(
                .POST, "/api/sandboxes/\(sandbox.id!)/stop",
                beforeRequest: { req in
                    req.headers.bearerAuthorization = .init(token: token)
                    try req.content.encode(["suspend": true])
                },
                afterResponse: { response in
                    #expect(response.status == .accepted)
                })
            let reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(reopened.desiredStatus == .suspended)
            #expect(reopened.suspensionComputeReserved)
            #expect(reopened.suspensionStorageBytes == 512)
        }
    }

    /// A plain stop suspends whenever it can (STR-312), and falls back to the
    /// historical pause when the agent hasn't reported a checkpoint estimate or
    /// the project's storage quota can't hold one. An explicit `suspend: true`
    /// still refuses instead of downgrading.
    @Test(
        "A plain stop suspends when admissible and pauses otherwise",
        arguments: [
            (estimate: Int64?.some(512), storageGB: Double?.none, expected: DesiredSandboxStatus.suspended),
            (estimate: nil, storageGB: nil, expected: .stopped),
            (estimate: 2 << 30, storageGB: 1, expected: .stopped),
        ])
    func defaultStopSuspendsWhenAdmissible(
        estimate: Int64?, storageGB: Double?, expected: DesiredSandboxStatus
    ) async throws {
        try await withSandboxTestApp { app, _, project, sandbox, token in
            _ = try await self.registerAgent(app: app, sandbox: sandbox)
            if let storageGB {
                _ = try await TestDataBuilder(db: app.db).createResourceQuota(
                    name: "tight storage", maxStorageGB: storageGB, project: project)
            }
            sandbox.status = .running
            sandbox.desiredStatus = .running
            sandbox.observedGeneration = 1
            sandbox.generation = 1
            sandbox.suspensionStorageEstimateBytes = estimate
            try await sandbox.save(on: app.db)
            try await app.testing().test(
                .POST, "/api/sandboxes/\(sandbox.id!)/stop",
                beforeRequest: { req in req.headers.bearerAuthorization = .init(token: token) },
                afterResponse: { response in #expect(response.status == .accepted) })
            let reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(reopened.desiredStatus == expected)
            #expect(reopened.suspensionComputeReserved)
            #expect(reopened.suspensionStorageBytes == (expected == .suspended ? estimate ?? 0 : 0))
        }
    }

    /// The agent claims the check VMM's allowance and two checkpoint copies on
    /// disk. A plain stop of a host without them pauses, rather than being
    /// accepted and then refused by the agent.
    @Test(
        "A plain stop pauses when the host has no room to verify a checkpoint",
        arguments: [
            (
                memory: Int64(128 << 20), disk: Int64(1024), suspend: Bool?.none,
                expected: DesiredSandboxStatus.suspended
            ),
            (memory: (128 << 20) - 1, disk: 1024, suspend: nil, expected: .stopped),
            (memory: 128 << 20, disk: 1023, suspend: nil, expected: .stopped),
            (memory: 0, disk: 0, suspend: true, expected: .suspended),
        ])
    func plainStopOnFullHost(
        memory: Int64, disk: Int64, suspend: Bool?, expected: DesiredSandboxStatus
    ) async throws {
        try await withSandboxTestApp { app, _, _, sandbox, token in
            let agentID = try await self.registerAgent(app: app, sandbox: sandbox)
            let agent = try #require(try await Agent.find(UUID(uuidString: agentID), on: app.db))
            agent.availableMemory = memory
            agent.availableDisk = disk
            try await agent.save(on: app.db)
            sandbox.status = .running
            sandbox.desiredStatus = .running
            sandbox.observedGeneration = 1
            sandbox.generation = 1
            sandbox.suspensionStorageEstimateBytes = 512
            try await sandbox.save(on: app.db)
            try await app.testing().test(
                .POST, "/api/sandboxes/\(sandbox.id!)/stop",
                beforeRequest: { req in
                    req.headers.bearerAuthorization = .init(token: token)
                    if let suspend { try req.content.encode(["suspend": suspend]) }
                },
                afterResponse: { response in #expect(response.status == .accepted) })
            let reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(reopened.desiredStatus == expected)
            #expect(reopened.suspensionStorageBytes == (expected == .suspended ? 512 : 0))
        }
    }

    @Test("Explicit suspend refuses over quota and explicit pause never suspends")
    func explicitStopModes() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, token in
            _ = try await self.registerAgent(app: app, sandbox: sandbox)
            _ = try await TestDataBuilder(db: app.db).createResourceQuota(
                name: "tight storage", maxStorageGB: 1, project: project)
            sandbox.status = .running
            sandbox.desiredStatus = .running
            sandbox.observedGeneration = 1
            sandbox.generation = 1
            sandbox.suspensionStorageEstimateBytes = 2 << 30
            try await sandbox.save(on: app.db)
            try await app.testing().test(
                .POST, "/api/sandboxes/\(sandbox.id!)/stop",
                beforeRequest: { req in
                    req.headers.bearerAuthorization = .init(token: token)
                    try req.content.encode(["suspend": true])
                },
                afterResponse: { response in #expect(response.status == .forbidden) })
            var reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(reopened.desiredStatus == .running)
            #expect(reopened.suspensionStorageBytes == 0)

            reopened.suspensionStorageEstimateBytes = 512
            try await reopened.save(on: app.db)
            try await app.testing().test(
                .POST, "/api/sandboxes/\(sandbox.id!)/stop",
                beforeRequest: { req in
                    req.headers.bearerAuthorization = .init(token: token)
                    try req.content.encode(["suspend": false])
                },
                afterResponse: { response in #expect(response.status == .accepted) })
            reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(reopened.desiredStatus == .stopped)
            #expect(reopened.suspensionStorageBytes == 0)
        }
    }

    @Test("Failed pre-destruction capture releases staging admission only after owner cleanup evidence")
    func suspensionFailedCaptureStorageCleanup() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            sandbox.status = .running
            sandbox.generation = 4
            sandbox.suspensionStorageBytes = 512
            try await sandbox.save(on: app.db)
            let report = ObservedSandboxState(
                sandboxId: try sandbox.requireID(), status: .running,
                observedGeneration: 3, lastError: "validation failed", failedGeneration: 4,
                suspensionStorageReservedBytes: 0)
            try await app.db.transaction { db in
                _ = try await SandboxSuspensionService.apply(report, to: sandbox, on: db)
            }
            let reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(reopened.suspensionStorageBytes == 0)
            #expect(reopened.suspensionComputeReserved)
        }
    }

    @Test(
        "A pending suspension gets more storage as the guest writes, within the quota",
        arguments: [
            (reported: 700, status: .running, estimate: 700, budget: 800),
            (reported: 700, status: .stopped, estimate: 700, budget: 800),
            (reported: 400, status: .running, estimate: 500, budget: 600),
            (reported: 2 << 30, status: .running, estimate: 500, budget: 600),
            (reported: 700, status: .suspended, estimate: 700, budget: 600),
        ] as [(reported: Int64, status: SandboxStatus, estimate: Int64, budget: Int64)])
    func pendingSuspensionGrowth(
        reported: Int64, status: SandboxStatus, estimate: Int64, budget: Int64
    ) async throws {
        try await withSandboxTestApp { app, _, project, sandbox, _ in
            let quota = try await TestDataBuilder(db: app.db).createResourceQuota(
                name: "tight storage", maxStorageGB: 1, project: project)
            sandbox.status = .running
            sandbox.desiredStatus = .suspended
            sandbox.generation = 4
            sandbox.observedGeneration = 3
            // An earlier checkpoint of 100 bytes is still held.
            sandbox.suspensionStorageBytes = 600
            sandbox.suspensionStorageEstimateBytes = 500
            try await sandbox.save(on: app.db)
            let report = ObservedSandboxState(
                sandboxId: try sandbox.requireID(), status: status, observedGeneration: 3,
                convergencePhase: "shutdown", suspensionStorageEstimateBytes: reported)
            try await app.db.transaction { db in
                if try await SandboxSuspensionService.apply(report, to: sandbox, on: db) {
                    try await sandbox.save(on: db)
                }
            }
            let reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(reopened.suspensionStorageEstimateBytes == estimate)
            #expect(reopened.suspensionStorageBytes == budget)
            let reservedAfter = try #require(try await ResourceQuota.find(quota.id, on: app.db)).reservedStorage
            // Admitting growth also recounts the quota, which this fixture left at zero.
            #expect(reservedAfter == (budget > 600 ? budget : 0))
        }
    }

    @Test("Schema downgrade refuses retained checkpoint ownership")
    func suspensionDowngradePreservesRecoveryState() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            let evidence = SandboxSuspensionEvidence(
                checkpointId: UUID(), generation: 1,
                storageBytes: 90, vmmDestroyed: false, verified: true)
            sandbox.suspensionEvidence = evidence
            sandbox.suspensionStorageBytes = 90
            try await sandbox.save(on: app.db)
            do {
                try await app.db.transaction { db in
                    try await AddSandboxSuspension().revert(on: db)
                }
                Issue.record("downgrade must retain checkpoint ownership")
            } catch {}
            let reopened = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(reopened.suspensionEvidence == evidence)
            #expect(reopened.suspensionStorageBytes == 90)
        }
    }

}

extension SandboxTests {
    @Test("Concurrent class placements preserve a single committed owner and ledger")
    func concurrentGuaranteedClassPlacements() async throws {
        try await withSandboxTestApp { app, _, _, sandbox, _ in
            let agentID = try await self.registerAgent(app: app, named: "class-atomic-agent", sandboxCapable: true)
            let agent = try #require(try await Agent.find(UUID(uuidString: agentID), on: app.db))
            let site = try #require(try await Site.find(agent.$site.id, on: app.db))
            sandbox.resourceClass = try site.resourceClasses()[0]
            try await sandbox.save(on: app.db)
            let stale = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            async let first: Void = app.workloadPlacement.createSandbox(sandbox: sandbox, db: app.db)
            async let second: Void = app.workloadPlacement.createSandbox(sandbox: stale, db: app.db)
            _ = try await (first, second)
            let persisted = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(persisted.hypervisorId == agentID)
            #expect(persisted.resourceClass == sandbox.resourceClass)
            #expect(persisted.admittedReservation?.cpuMicroUnits == 1_000_000)
            #expect(
                persisted.admittedReservation?.effectiveMemoryBytes
                    == WorkloadMemoryReservation.sandbox(memoryBytes: sandbox.memory).effectiveBytes)
            let claims = await app.coordination.activeReservations(agentIds: [agentID])
            #expect(claims[agentID]?.cpuMicroUnits == 1_000_000)
            let cached = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            cached.admittedReservation = nil
            try await app.db.transaction { tx in
                #expect(try await cached.lockAndRefresh(on: tx))
                try await cached.save(on: tx)
            }
            #expect(
                try await Sandbox.find(sandbox.id, on: app.db)?.admittedReservation == persisted.admittedReservation)
        }
    }
}

extension SandboxTests {
    @Test("Metadata edits retain the admitted class and physical commitment")
    func metadataPreservesClassAdmission() async throws {
        try await withSandboxTestApp { app, _, project, sandbox, token in
            let site = Site(
                name: "Metadata class site", organizationScope: .organization(try #require(project.$organization.id)))
            try await site.save(on: app.db)
            let snapshot = try site.resourceClasses()[0]
            let admitted = WorkloadAdmittedReservation(
                cpus: sandbox.cpus, memory: .sandbox(memoryBytes: sandbox.memory), policy: .guaranteed)
            sandbox.resourceClass = snapshot
            sandbox.admittedReservation = admitted
            try await sandbox.save(on: app.db)
            try await app.testing().test(
                .PUT, "/api/sandboxes/\(try sandbox.requireID())",
                beforeRequest: { request in
                    request.headers.bearerAuthorization = BearerAuthorization(token: token)
                    request.headers.contentType = .json
                    request.body = ByteBuffer(string: "{\"name\":\"renamed-class-sandbox\",\"ttlSeconds\":600}")
                }, afterResponse: { response in #expect(response.status == .ok) })
            let saved = try #require(try await Sandbox.find(sandbox.id, on: app.db))
            #expect(saved.name == "renamed-class-sandbox" && saved.ttlSeconds == 600)
            #expect(saved.resourceClass == snapshot && saved.admittedReservation == admitted)
        }
    }
}
