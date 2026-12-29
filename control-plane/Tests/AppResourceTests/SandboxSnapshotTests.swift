import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Tests for the sandbox snapshot / checkpoint-resume surface (issue #426):
/// desired snapshot artifacts, quota admission, observed-state completion,
/// restore compatibility, export storage, and deletion guards.
@Suite("Sandbox Snapshot Tests", .serialized, .postgresFixture)
final class SandboxSnapshotTests {

    private func withSnapshotTestApp(
        _ test: (Application, User, Project, Sandbox, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "snapuser",
                email: "snap@example.com",
                displayName: "Snapshot User",
                isSystemAdmin: false
            )
            let org = try await builder.createOrganization(name: "Snapshot Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)

            let project = try await builder.createProject(
                name: "Snapshot Project",
                description: "Project for snapshot tests",
                organization: org
            )
            let sandbox = try await builder.createSandbox(name: "snap-sandbox", project: project)
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, user, project, sandbox, token)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    /// Registers an agent with structured Firecracker snapshot support and
    /// maps the sandbox onto it as a running, agent-confirmed workload.
    private func placeOnCapableAgent(
        app: Application,
        sandbox: Sandbox,
        supportsSnapshots: Bool = true,
        status: SandboxStatus = .running
    ) async throws -> String {
        let agentID = try await TestDataBuilder(db: app.db).registerAgent(
            on: app,
            named: "snapshot-agent",
            hostname: "test-host",
            hypervisors: [
                HypervisorSupport(
                    type: .firecracker,
                    available: true,
                    accelerated: true,
                    supportsSnapshots: supportsSnapshots)
            ],
            sandboxCapable: true)

        sandbox.hypervisorId = agentID
        sandbox.setStatus(status)
        sandbox.observedGeneration = 1
        sandbox.generation = 1
        if status == .running {
            sandbox.desiredStatus = .running
        }
        try await sandbox.save(on: app.db)
        return agentID
    }

    // MARK: - Create guards

    @Test("Snapshotting an unplaced sandbox is refused")
    func createRefusesUnplaced() async throws {
        try await withSnapshotTestApp { app, _, _, sandbox, token in
            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("Snapshotting a transitional sandbox is refused")
    func createRefusesTransitionalState() async throws {
        try await withSnapshotTestApp { app, _, _, sandbox, token in
            _ = try await placeOnCapableAgent(app: app, sandbox: sandbox, status: .starting)

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("Snapshotting via an agent without snapshot support is refused")
    func createRefusesIncapableAgent() async throws {
        try await withSnapshotTestApp { app, _, _, sandbox, token in
            _ = try await placeOnCapableAgent(
                app: app, sandbox: sandbox, supportsSnapshots: false)

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("snapshot backend is unavailable"))
            }
        }
    }

    // MARK: - Create

    @Test("POST snapshots returns 202 and inserts the snapshot as desired state")
    func createAcceptsAsDesiredState() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            _ = try await placeOnCapableAgent(app: app, sandbox: sandbox, status: .running)

            var accepted: AcceptedMutation<SandboxSnapshotResponse>?
            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["name": "before-upgrade"])
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedMutation<SandboxSnapshotResponse>.self)
            }

            let body = try #require(accepted)
            #expect(body.resource.name == "before-upgrade")
            #expect(body.targetGeneration == 1)
            #expect(!body.resource.conditions.converged)

            let snapshot = try #require(
                await SandboxSnapshot.query(on: app.db)
                    .filter(\.$sandbox.$id == sandbox.id!)
                    .first())
            #expect(snapshot.agentId == sandbox.hypervisorId)
            #expect(snapshot.desiredStatus == .present)
            // The admission estimate stands until the agent reports a real
            // figure on its observed report; an unmeasured footprint must never
            // silently become a free one.
            #expect(snapshot.size == sandbox.memory)
            // Resume is the default capture mode, and it is durable: a desired
            // entry is re-assembled on every sync, long after this request.
            #expect(snapshot.captureMode == .resume)

            // Creating it gives its creator no role on it (STR-582).
            #expect(try await grantsOnSingleResources(on: app.db) == [])
        }
    }

    /// Checkpoint-and-stop has two halves, and both have to land in the same
    /// transaction. The *capture* leaves the microVM paused, which the agent
    /// reads off the artifact's durable `captureMode`; the *lasting* intent is
    /// the sandbox's own desired state, so the reconciler does not resume it on
    /// the next level-triggered pass.
    @Test("Checkpoint-and-stop records the capture mode and stops the sandbox")
    func createWithStopSetsDesiredStopped() async throws {
        try await withSnapshotTestApp { app, _, _, sandbox, token in
            _ = try await placeOnCapableAgent(app: app, sandbox: sandbox, status: .running)

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["stop": true])
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }

            let snapshot = try #require(
                await SandboxSnapshot.query(on: app.db)
                    .filter(\.$sandbox.$id == sandbox.id!)
                    .first())
            #expect(snapshot.captureMode == .stop)

            let settled = try #require(await Sandbox.find(sandbox.id, on: app.db))
            #expect(settled.desiredStatus == .stopped)
            #expect(settled.generation == 2)
        }
    }

    @Test("A malformed snapshot request body is rejected instead of defaulted")
    func createRejectsMalformedBody() async throws {
        try await withSnapshotTestApp { app, _, _, sandbox, token in
            _ = try await placeOnCapableAgent(app: app, sandbox: sandbox, status: .running)

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                // `stop` must be a Bool; masking this behind defaults would
                // silently run the wrong checkpoint mode.
                try req.content.encode(["stop": "yes-please"])
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }

            let snapshots = try await SandboxSnapshot.query(on: app.db).count()
            #expect(snapshots == 0)
        }
    }

    /// The "operation already pending" mutex is gone with the operation row
    /// (STR-147, extended to artifacts in STR-150). A snapshot is its own
    /// resource with its own generation, so it no longer contends with the
    /// sandbox's other mutations at all.
    @Test("A snapshot is accepted while another sandbox mutation is pending")
    func createAllowsConcurrentOperations() async throws {
        try await withSnapshotTestApp { app, _, _, sandbox, token in
            _ = try await placeOnCapableAgent(app: app, sandbox: sandbox, status: .running)

            // An unconverged boot on the sandbox: desired state moved, the
            // agent has not caught up.
            sandbox.setFixtureDesiredStatus(.running)
            sandbox.extendConvergenceDeadline(by: 600)
            try await sandbox.save(on: app.db)

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }
        }
    }

    @Test("Storage quota admission rejects a snapshot that does not fit")
    func createRejectedByStorageQuota() async throws {
        try await withSnapshotTestApp { app, _, project, sandbox, token in
            _ = try await placeOnCapableAgent(app: app, sandbox: sandbox, status: .running)

            // Sandbox memory is 1 GiB; half a gigabyte of storage quota
            // cannot admit the estimate.
            let builder = TestDataBuilder(db: app.db)
            _ = try await builder.createResourceQuota(
                name: "tiny-storage",
                maxVCPUs: 10,
                maxMemoryGB: 20,
                maxStorageGB: 0.5,
                maxVMs: 5,
                project: project
            )

            try await app.test(.POST, "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
                #expect(res.body.string.lowercased().contains("quota"))
            }

            // The rejection rolled the whole transaction back: no snapshot row
            // and no recorded mutation survive.
            let snapshots = try await SandboxSnapshot.query(on: app.db).count()
            #expect(snapshots == 0)
            let requested = try await ResourceEvent.query(on: app.db)
                .filter(\.$resourceKind == .sandboxSnapshot)
                .count()
            #expect(requested == 0)
        }
    }

    // MARK: - List

    @Test("GET snapshots lists the sandbox's snapshots")
    func listReturnsSnapshots() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            let snapshot = SandboxSnapshot(
                name: "seeded",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: "agent-1",
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.size = 42
            snapshot.guestControlProtocolVersion =
                SandboxGuestControlProtocol.currentVersion
            snapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
            try await snapshot.save(on: app.db)

            try await app.test(.GET, "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let listed = try res.content.decode(PagedResponse<SandboxSnapshotResponse>.self).items
                #expect(listed.count == 1)
                #expect(listed.first?.name == "seeded")
                #expect(listed.first?.status == .ready)
                #expect(listed.first?.size == 42)
                #expect(
                    listed.first?.guestControlProtocolVersion
                        == SandboxGuestControlProtocol.currentVersion)
                #expect(listed.first?.forkLayoutVersion == SandboxSnapshotForkLayout.currentVersion)
            }
        }
    }

    // MARK: - Delete

    @Test("Deleting a snapshot with no reachable agent removes the row directly")
    func deleteWithoutAgentRemovesRow() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            let snapshot = SandboxSnapshot(
                name: "orphaned",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: nil,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
            try await snapshot.save(on: app.db)

            try await app.test(
                .DELETE,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }

            var removed = false
            for _ in 0..<40 {
                if try await SandboxSnapshot.find(snapshot.id, on: app.db) == nil {
                    removed = true
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(removed)
        }
    }

    /// The `.creating` refusal is gone with the operation row that owned the
    /// snapshot's resolution. Deletion is level-triggered and the agent's
    /// teardown is idempotent, so there is no half-finished capture a delete
    /// could interrupt into an inconsistent state (STR-150).
    @Test("A snapshot still capturing can be deleted")
    func deleteAcceptsCreating() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            let snapshot = SandboxSnapshot(
                name: "in-flight",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: nil,
                createdByID: user.id!)
            try await snapshot.save(on: app.db)

            try await app.test(
                .DELETE,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }
        }
    }

    // MARK: - Restore

    @Test("A live fork protects its source snapshot and source sandbox")
    func liveForkProtectsLineage() async throws {
        try await withSnapshotTestApp { app, user, project, sandbox, token in
            let snapshot = SandboxSnapshot(
                name: "fork-source",
                sandboxID: sandbox.id!,
                projectID: project.id!,
                environment: sandbox.environment,
                agentId: nil,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
            try await snapshot.save(on: app.db)

            let fork = Sandbox(
                name: "live-fork",
                projectID: project.id!,
                environment: sandbox.environment,
                image: sandbox.image,
                cpus: sandbox.cpus,
                memory: sandbox.memory,
                restoredFromSnapshotId: snapshot.id)
            try await fork.save(on: app.db)

            try await app.test(
                .DELETE,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("forked"))
            }

            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)/restore"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("live forks"))
            }

            try await app.test(.DELETE, "/api/sandboxes/\(sandbox.id!.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("forks derived"))
            }
        }
    }

    @Test("Restore refuses a snapshot that is not ready")
    func restoreRefusesNotReady() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            let agentId = try await placeOnCapableAgent(app: app, sandbox: sandbox, status: .stopped)
            let snapshot = SandboxSnapshot(
                name: "broken",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .error
            try await snapshot.save(on: app.db)

            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)/restore"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("Restore refuses when the sandbox moved off the snapshot's agent")
    func restoreRefusesAgentMismatch() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            _ = try await placeOnCapableAgent(app: app, sandbox: sandbox, status: .stopped)
            let snapshot = SandboxSnapshot(
                name: "elsewhere",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: "some-other-agent",
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
            try await snapshot.save(on: app.db)

            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)/restore"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("cross-agent"))
            }
        }
    }

    @Test("Restore returns 202 and writes the restore nonce onto the sandbox")
    func restoreAcceptsAndWritesTheNonce() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            let agentId = try await placeOnCapableAgent(app: app, sandbox: sandbox, status: .stopped)
            let snapshot = SandboxSnapshot(
                name: "checkpoint",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
            try await snapshot.save(on: app.db)

            var accepted: AcceptedMutation<SandboxDetailResponse>?
            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)/restore"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedMutation<SandboxDetailResponse>.self)
            }
            let body = try #require(accepted)
            #expect(body.targetGeneration == 2)

            // A restore is an edge-nonce (STR-151): a count of how many times it
            // was asked for plus the snapshot it names, applied once by the
            // agent against its own durable record. Desired state flips to
            // running alongside — a restored guest resumes.
            let stored = try await Sandbox.find(sandbox.id, on: app.db)
            #expect(stored?.restoreGeneration == 1)
            #expect(stored?.restoreSnapshotID == snapshot.id)
            #expect(stored?.desiredStatus == .running)
            #expect(stored?.generation == 2)
            // Distinct from the fork lineage field, which a rewind never touches.
            #expect(stored?.restoredFromSnapshotId == nil)

            try await app.test(
                .DELETE, "/api/sandboxes/\(sandbox.id!)/snapshots/\(snapshot.id!)"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
            let restored = try #require(stored)
            restored.observedGeneration = restored.generation
            try await restored.save(on: app.db)
            #expect(try await SnapshotDeletionGuard.blocker(for: snapshot, on: app.db) == nil)
        }
    }

    @Test("Restore refuses a legacy checkpoint with a purge and recapture path")
    func restoreRefusesLegacyGuestProtocol() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            let agentId = try await placeOnCapableAgent(
                app: app, sandbox: sandbox, status: .stopped)
            let snapshot = SandboxSnapshot(
                name: "legacy-checkpoint",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion =
                SandboxGuestControlProtocol.currentVersion - 1
            try await snapshot.save(on: app.db)

            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)/restore"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("unsupported guest control protocol"))
                #expect(res.body.string.contains("Delete this snapshot and recapture"))
            }
        }
    }

    /// Wire compatibility and backend support are different questions (issue
    /// #415): an agent with no sandbox-snapshot backend reads the nonce and can do nothing
    /// with it, which would surface as a `degraded` condition an hour later
    /// rather than a `409` naming the remedy.
    @Test("Restore is refused when the agent advertises no snapshot backend")
    func restoreRefusesAgentWithoutSnapshotCapability() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            let agentId = try await placeOnCapableAgent(
                app: app, sandbox: sandbox, supportsSnapshots: false, status: .stopped)
            let snapshot = SandboxSnapshot(
                name: "checkpoint",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
            try await snapshot.save(on: app.db)

            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)/restore"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("snapshot backend"))
            }

            #expect(try await Sandbox.find(sandbox.id, on: app.db)?.restoreGeneration == 0)
        }
    }

    // MARK: - Quota accounting

    @Test("Quota resync counts non-error snapshot sizes into reserved storage")
    func quotaResyncCountsSnapshotStorage() async throws {
        try await withSnapshotTestApp { app, user, project, sandbox, _ in
            let builder = TestDataBuilder(db: app.db)
            let quota = try await builder.createResourceQuota(
                name: "storage-quota",
                maxStorageGB: 100,
                project: project
            )

            let ready = SandboxSnapshot(
                name: "counted",
                sandboxID: sandbox.id!,
                projectID: project.id!,
                environment: sandbox.environment,
                agentId: "agent-1",
                createdByID: user.id!)
            ready.status = .ready
            ready.size = 5 * 1024 * 1024 * 1024
            try await ready.save(on: app.db)

            let errored = SandboxSnapshot(
                name: "not-counted",
                sandboxID: sandbox.id!,
                projectID: project.id!,
                environment: sandbox.environment,
                agentId: "agent-1",
                createdByID: user.id!)
            errored.status = .error
            errored.size = 7 * 1024 * 1024 * 1024
            try await errored.save(on: app.db)

            let scope = try await QuotaUsageAggregator.scope(of: quota, on: app.db)
            let storage = try await QuotaUsageAggregator.snapshotStorageBytes(in: scope, on: app.db)
            #expect(storage == 5 * 1024 * 1024 * 1024)
        }
    }

    // MARK: - Mobility (issue #428)

    /// Registers an agent with the full mobility surface: current wire
    /// protocol, an available Firecracker with a probed version, host CPU
    /// model, and architecture — the compatibility inputs cross-agent
    /// restore placement reads.
    private func registerMobilityAgent(
        app: Application,
        named name: String,
        firecrackerVersion: String? = "1.7.0",
        cpuModel: String? = "TestCPU 3000",
        architecture: CPUArchitecture? = CPUArchitecture.current,
        protocolMajor: Int = Int(AgentProtocolCompatibility.major),
        protocolCapabilities: [String] = []
    ) async throws -> String {
        try await TestDataBuilder(db: app.db).registerAgent(
            on: app,
            named: name,
            hostname: "\(name)-host",
            architecture: architecture,
            hypervisors: [
                HypervisorSupport(
                    type: .firecracker, available: true, accelerated: true,
                    version: firecrackerVersion)
            ],
            protocolMajor: protocolMajor,
            protocolCapabilities: protocolCapabilities,
            sandboxCapable: true,
            hostInfo: HostInfo(cpuModel: cpuModel))
    }

    /// Seeds a ready snapshot with a complete export record.
    private func seedExportedSnapshot(
        app: Application, user: User, sandbox: Sandbox,
        agentId: String?,
        firecrackerVersion: String? = "1.7.0",
        architecture: String? = CPUArchitecture.current.protocolValue,
        cpuTemplate: String? = nil,
        sourceCPUModel: String? = "TestCPU 3000"
    ) async throws -> SandboxSnapshot {
        let snapshot = SandboxSnapshot(
            name: "exported",
            sandboxID: sandbox.id!,
            projectID: sandbox.$project.id,
            environment: sandbox.environment,
            agentId: agentId,
            createdByID: user.id!)
        snapshot.status = .ready
        snapshot.size = 64
        snapshot.firecrackerVersion = firecrackerVersion
        snapshot.architecture = architecture
        snapshot.cpuTemplate = cpuTemplate
        snapshot.sourceCPUModel = sourceCPUModel
        snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
        snapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
        snapshot.exportedArtifacts = SandboxSnapshotArtifactKind.knownCases.map {
            SandboxSnapshotExportedArtifact(kind: $0, sizeBytes: 16, sha256: String(repeating: "0", count: 64))
        }
        snapshot.exportedAt = Date()
        try await snapshot.save(on: app.db)
        return snapshot
    }

    @Test("A fork with a disk size isn't placed on a host that would download the empty parts too")
    func forkWithDiskSizeNeedsCurrentHost() async throws {
        try await withSnapshotTestApp { app, user, project, source, _ in
            _ = try await registerMobilityAgent(app: app, named: "old")
            let snapshot = try await seedExportedSnapshot(app: app, user: user, sandbox: source, agentId: nil)
            let fork = try await TestDataBuilder(db: app.db).createSandbox(name: "fork", project: project)
            fork.restoredFromSnapshotId = snapshot.id
            fork.disk = 20 << 30
            try await fork.save(on: app.db)

            await #expect(throws: (any Error).self) {
                try await app.workloadPlacement.createSandbox(sandbox: fork, db: app.db)
            }
            #expect(try await Sandbox.find(fork.id, on: app.db)?.hypervisorId == nil)

            let current = try await registerMobilityAgent(
                app: app, named: "current", protocolCapabilities: [AgentProtocolCompatibility.sandboxDiskSize])
            try await app.workloadPlacement.createSandbox(sandbox: fork, db: app.db)
            #expect(try await Sandbox.find(fork.id, on: app.db)?.hypervisorId == current)
        }
    }

    @Test("Export refuses a snapshot that is not ready")
    func exportRefusesNotReady() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            let agentId = try await placeOnCapableAgent(app: app, sandbox: sandbox)
            let snapshot = SandboxSnapshot(
                name: "broken",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .error
            try await snapshot.save(on: app.db)

            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)/export"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    /// Export is a placement fact, not a verb (STR-150): the request records
    /// that a copy *should* exist and the agent converges by uploading. The
    /// snapshot stays unconverged until the upload route has hashed every
    /// artifact itself — the agent's word is never enough.
    @Test("Export returns 202 and records the desire without completing it")
    func exportAcceptsAsPlacementFact() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            let agentId = try await placeOnCapableAgent(app: app, sandbox: sandbox)
            let snapshot = SandboxSnapshot(
                name: "to-export",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.observedGeneration = snapshot.generation
            try await snapshot.save(on: app.db)

            var accepted: AcceptedMutation<SandboxSnapshotResponse>?
            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)/export"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
                accepted = try res.content.decode(AcceptedMutation<SandboxSnapshotResponse>.self)
            }

            let body = try #require(accepted)
            #expect(body.resource.exportDesired)
            #expect(!body.resource.conditions.converged)
            let current = try #require(await SandboxSnapshot.find(snapshot.id, on: app.db))
            #expect(current.exportDesired)
            #expect(current.generation > snapshot.observedGeneration)
            #expect(current.exportedAt == nil)
            // A failed export leaves the snapshot itself untouched.
            #expect(current.status == .ready)
        }
    }

    @Test("Agent mTLS artifact upload records integrity and download streams the bytes back")
    func artifactUploadAndDownloadRoundTripOverAgentMTLS() async throws {
        try await withSnapshotTestApp { app, user, project, sandbox, _ in
            let builder = TestDataBuilder(db: app.db)
            let scope = OrganizationScope.organization(try #require(project.$organization.id))
            let holder = try await builder.createAgent(named: "transfer-agent", organizationScope: scope)
            let other = try await builder.createAgent(named: "other-agent", organizationScope: scope)
            let storeRoot = NSTemporaryDirectory() + "snapshot-transfer-\(UUID().uuidString)"
            app.imageObjectStore = FilesystemImageObjectStore(rootPath: storeRoot)
            defer { try? FileManager.default.removeItem(atPath: storeRoot) }

            // XFCC trust requires loopback provenance, which Vapor's in-memory
            // test harness cannot provide — bind a real ephemeral port (the
            // ImageDownloadMTLSTests pattern) and rely on the XFCC URI alone
            // (no trust bundle configured).
            app.spireService = SPIREService(
                config: SPIREServiceConfig(enabled: true, trustDomain: "strato.local"),
                logger: app.logger, httpClient: app.client)
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let outcome: Result<Void, any Error>
            do {
                let port = try #require(
                    app.http.server.shared.localAddress?.port,
                    "HTTP server did not report a bound port")

                let snapshot = SandboxSnapshot(
                    name: "transfer",
                    sandboxID: sandbox.id!,
                    projectID: sandbox.$project.id,
                    environment: sandbox.environment,
                    agentId: try holder.requireID().uuidString,
                    createdByID: user.id!)
                snapshot.status = .ready
                snapshot.size = 1 << 20
                try await snapshot.save(on: app.db)

                let payload = "checkpointed guest memory bytes"
                let path = SandboxSnapshot.artifactTransferPath(
                    sandboxId: sandbox.id!, snapshotId: snapshot.id!, kind: .memory)
                let uri = URI(string: "http://127.0.0.1:\(port)\(path)")
                let xfcc = ("X-Forwarded-Client-Cert", "URI=spiffe://strato.local/agent/transfer-agent")
                func transfer(_ method: HTTPMethod, as agent: String) async throws -> ClientResponse {
                    try await app.client.send(method, to: uri) { req in
                        req.headers.add(name: xfcc.0, value: "URI=spiffe://strato.local/agent/\(agent)")
                        if method == .PUT { req.body = ByteBuffer(string: payload) }
                    }
                }

                // Holding the snapshot isn't enough until an export is wanted.
                #expect(try await transfer(.PUT, as: "transfer-agent").status == .forbidden)
                snapshot.exportDesired = true
                try await snapshot.save(on: app.db)
                #expect(try await transfer(.PUT, as: "other-agent").status == .forbidden)
                #expect(try await transfer(.PUT, as: "unregistered").status == .forbidden)
                #expect(try await SandboxSnapshot.find(snapshot.id, on: app.db)?.exportedArtifacts == nil)

                let uploadResponse = try await app.client.put(uri) { req in
                    req.headers.add(name: xfcc.0, value: xfcc.1)
                    req.body = ByteBuffer(string: payload)
                }
                #expect(uploadResponse.status == .ok)

                let uploaded = try #require(await SandboxSnapshot.find(snapshot.id, on: app.db))
                let recorded = try #require(uploaded.exportedArtifact(for: .memory))
                #expect(recorded.sizeBytes == Int64(payload.utf8.count))
                #expect(recorded.sha256.count == 64)
                // One landed artifact is not a complete export.
                #expect(uploaded.exportedAt == nil)

                // Nothing on either agent restores from the snapshot yet, not
                // even on the one that made it.
                #expect(try await transfer(.GET, as: "other-agent").status == .forbidden)
                #expect(try await transfer(.GET, as: "transfer-agent").status == .forbidden)

                // A sandbox that moved to the other agent, to be rewound there.
                sandbox.hypervisorId = try other.requireID().uuidString
                sandbox.restoreSnapshotID = snapshot.id
                try await sandbox.save(on: app.db)
                #expect(try await transfer(.GET, as: "other-agent").status == .ok)
                #expect(try await transfer(.GET, as: "transfer-agent").status == .forbidden)
                sandbox.restoreSnapshotID = nil
                try await sandbox.save(on: app.db)
                #expect(try await transfer(.GET, as: "other-agent").status == .forbidden)

                let fork = try await builder.createSandbox(name: "fork", project: project)
                fork.hypervisorId = try other.requireID().uuidString
                fork.restoredFromSnapshotId = snapshot.id
                try await fork.save(on: app.db)
                let downloadResponse = try await transfer(.GET, as: "other-agent")
                #expect(downloadResponse.status == .ok)
                let body = downloadResponse.body.map { String(buffer: $0) } ?? ""
                #expect(body == payload)

                // Nothing to identify the caller by at all.
                let anonymous = try await app.client.get(uri)
                #expect(anonymous.status == .unauthorized)

                // A non-agent SPIFFE identity is refused too.
                let nonAgent = try await app.client.get(uri) { req in
                    req.headers.add(
                        name: xfcc.0, value: "URI=spiffe://strato.local/control-plane")
                }
                #expect(nonAgent.status == .forbidden)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            await app.server.shutdown()
            try outcome.get()
        }
    }

    /// STR-400. The files hold the guest's memory, so a download takes the
    /// permission that makes the copy, and waits like a fork does for a
    /// credential in that memory to expire.
    @Test("People who may export a snapshot can download its files")
    func artifactDownloadForPeople() async throws {
        try await withSnapshotTestApp { app, user, project, sandbox, token in
            let storeRoot = NSTemporaryDirectory() + "snapshot-download-\(UUID().uuidString)"
            app.imageObjectStore = FilesystemImageObjectStore(rootPath: storeRoot)
            defer { try? FileManager.default.removeItem(atPath: storeRoot) }

            let snapshot = try await seedExportedSnapshot(app: app, user: user, sandbox: sandbox, agentId: nil)
            snapshot.name = "before \"v2\""
            snapshot.guestCredentialNotAfter = Date(timeIntervalSince1970: 0)
            try await snapshot.save(on: app.db)
            let snapshotID = try snapshot.requireID()
            let writer = try await app.imageObjectStore.openWriter(
                key: SandboxSnapshotObjectKey.artifact(
                    projectId: sandbox.$project.id, snapshotId: snapshotID, kind: .rootfs))
            try await writer.write(ByteBuffer(string: "root filesystem"))
            try await writer.finish()

            let path = SandboxSnapshot.artifactTransferPath(
                sandboxId: try sandbox.requireID(), snapshotId: snapshotID, kind: .rootfs)
            func download(
                _ method: HTTPMethod = .GET, token: String?, range: String? = nil,
                _ check: (TestingHTTPResponse) throws -> Void
            ) async throws {
                try await app.test(method, path) { req in
                    if let token { req.headers.bearerAuthorization = BearerAuthorization(token: token) }
                    if let range { req.headers.replaceOrAdd(name: .range, value: range) }
                } afterResponse: { res in
                    try check(res)
                }
            }

            try await download(token: token) { res in
                #expect(res.status == .ok)
                #expect(res.body.string == "root filesystem")
                #expect(
                    res.headers.first(name: .contentDisposition)
                        == "attachment; filename=\"before__v2_-rootfs.ext4\"")
            }
            try await download(token: token, range: "bytes=0-3") { res in
                #expect(res.status == .partialContent)
                #expect(res.body.string == "root")
            }

            try await download(token: nil) { #expect($0.status == .unauthorized) }
            // Uploading stays with agents, whoever asks.
            try await download(.PUT, token: token) { #expect($0.status == .unauthorized) }

            let viewer = try await TestDataBuilder(db: app.db).createUser(
                username: "snapshot-viewer", email: "snapshot-viewer@example.com")
            try await RoleBindingService.grant(
                principalType: .user, principalID: viewer.requireID(), role: .viewer,
                nodeType: .project, nodeID: project.requireID(), createdBy: nil, on: app.db)
            let viewerToken = try await viewer.generateAPIKey(on: app.db)
            try await download(token: viewerToken) { #expect($0.status == .forbidden) }

            snapshot.guestCredentialNotAfter = Date().addingTimeInterval(600)
            try await snapshot.save(on: app.db)
            try await download(token: token) { res in
                #expect(res.status == .conflict)
                #expect(res.headers.first(name: "Retry-After") != nil)
                #expect(res.body.string.contains("cannot be downloaded"))
            }

            snapshot.guestCredentialNotAfter = Date(timeIntervalSince1970: 0)
            snapshot.exportedAt = nil
            try await snapshot.save(on: app.db)
            try await download(token: token) { #expect($0.status == .conflict) }

            snapshot.exportedAt = Date()
            try await snapshot.save(on: app.db)
            try await app.imageObjectStore.delete(
                key: SandboxSnapshotObjectKey.artifact(
                    projectId: sandbox.$project.id, snapshotId: snapshotID, kind: .rootfs))
            try await download(token: token) { #expect($0.status == .notFound) }

            // A copy of a guest's memory leaves a trace, though it is a read,
            // and the trace says how each attempt ended.
            await app.audit.flush()
            let audited = try await AuditEvent.query(on: app.db)
                .filter(\.$method == "GET").filter(\.$path == path).all().compactMap(\.status)
            #expect(audited.sorted() == [200, 206, 401, 403, 404, 409, 409])
        }
    }

    @Test("Cross-agent restore refuses an incompatible target and accepts a compatible one")
    func crossAgentRestoreCompatibilityGate() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            // Target agent: current wire, Firecracker 1.7.0, known CPU model.
            let targetId = try await registerMobilityAgent(app: app, named: "restore-target")
            sandbox.hypervisorId = targetId
            sandbox.setStatus(.stopped)
            sandbox.observedGeneration = 1
            sandbox.generation = 1
            try await sandbox.save(on: app.db)

            // Firecracker version mismatch blocks the restore.
            let mismatched = try await seedExportedSnapshot(
                app: app, user: user, sandbox: sandbox,
                agentId: "some-other-agent", firecrackerVersion: "1.6.0")
            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(mismatched.id!.uuidString)/restore"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("Firecracker"))
            }

            // An un-templated snapshot from a different CPU model is blocked.
            let cpuMismatch = try await seedExportedSnapshot(
                app: app, user: user, sandbox: sandbox,
                agentId: "some-other-agent", sourceCPUModel: "OtherCPU 9000")
            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(cpuMismatch.id!.uuidString)/restore"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("CPU template"))
            }

            // Same Firecracker + identical CPU model: accepted (202). The gate
            // under test is the accept; the nonce it writes is what the target
            // agent converges on, and the exported artifacts' descriptors are
            // resolved at sync assembly rather than stored here.
            let compatible = try await seedExportedSnapshot(
                app: app, user: user, sandbox: sandbox, agentId: "some-other-agent")
            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(compatible.id!.uuidString)/restore"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }
            let stored = try await Sandbox.find(sandbox.id, on: app.db)
            #expect(stored?.restoreGeneration == 1)
            #expect(stored?.restoreSnapshotID == compatible.id)
        }
    }

    @Test("Cross-agent restore of an unexported snapshot demands an export")
    func crossAgentRestoreRequiresExport() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            let targetId = try await registerMobilityAgent(app: app, named: "unexported-target")
            sandbox.hypervisorId = targetId
            sandbox.setStatus(.stopped)
            sandbox.observedGeneration = 1
            try await sandbox.save(on: app.db)

            let snapshot = SandboxSnapshot(
                name: "local-only",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: "some-other-agent",
                createdByID: user.id!)
            snapshot.status = .ready
            snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
            try await snapshot.save(on: app.db)

            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)/restore"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("export"))
            }
        }
    }

    @Test("Deleting an exported snapshot removes its objects from the store")
    func deleteRemovesExportedObjects() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, token in
            let storeRoot = NSTemporaryDirectory() + "snapshot-delete-\(UUID().uuidString)"
            app.imageObjectStore = FilesystemImageObjectStore(rootPath: storeRoot)
            defer { try? FileManager.default.removeItem(atPath: storeRoot) }

            let snapshot = try await seedExportedSnapshot(
                app: app, user: user, sandbox: sandbox, agentId: nil)
            let key = SandboxSnapshotObjectKey.artifact(
                projectId: sandbox.$project.id, snapshotId: snapshot.id!, kind: .memory)
            let writer = try await app.imageObjectStore.openWriter(key: key)
            try await writer.write(ByteBuffer(string: "bytes"))
            try await writer.finish()
            // Hoisted out of `#expect`: `#expect(try await …)` crashes the
            // Xcode 27 beta compiler.
            let stored = try await app.imageObjectStore.exists(key: key)
            #expect(stored)

            try await app.test(
                .DELETE,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }
            // The exported copy is removed by `SandboxSnapshot.reap`, which
            // runs when the last finalizer clears — here immediately, since the
            // snapshot has no agent to confirm anything.
            var stillThere = true
            for _ in 0..<40 {
                stillThere = (try? await app.imageObjectStore.exists(key: key)) ?? false
                if !stillThere { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(!stillThere)
        }
    }

    @Test("Deleting the sandbox cascades its snapshot rows")
    func sandboxDeleteCascadesSnapshots() async throws {
        try await withSnapshotTestApp { app, user, _, sandbox, _ in
            let snapshot = SandboxSnapshot(
                name: "doomed",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: nil,
                createdByID: user.id!)
            snapshot.status = .ready
            try await snapshot.save(on: app.db)

            try await sandbox.delete(on: app.db)

            let remaining = try await SandboxSnapshot.query(on: app.db).count()
            #expect(remaining == 0)
        }
    }

    // MARK: - Export admission (issue #428 review)

    @Test("Export is denied for an operator (sandbox:export is editor and above)")
    func exportRequiresExportPermission() async throws {
        try await withSnapshotTestApp { app, user, project, sandbox, _ in
            // An operator can drive the sandbox lifecycle but holds neither
            // sandbox:snapshot nor sandbox:export — the per-verb gate now
            // falls out of role membership (the registry pins which roles
            // carry export; CedarSchemaTests prove the closure).
            let builder = TestDataBuilder(db: app.db)
            let operatorUser = try await builder.createUser(
                username: "snap-operator", email: "snap-operator@example.com")
            try await RoleBindingService.grant(
                principalType: .user, principalID: operatorUser.id!, role: .operator,
                nodeType: .project, nodeID: project.id!, createdBy: nil, on: app.db)
            let token = try await operatorUser.generateAPIKey(on: app.db)
            let agentId = try await placeOnCapableAgent(app: app, sandbox: sandbox)
            let snapshot = SandboxSnapshot(
                name: "viewer-cannot-export",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .ready
            try await snapshot.save(on: app.db)

            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)/export"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            // Nothing was recorded: admission refused before anything started.
            let requested = try await ResourceEvent.query(on: app.db)
                .filter(\.$resourceKind == .sandboxSnapshot)
                .count()
            #expect(requested == 0)
        }
    }

    @Test(
        "Export is refused when the exported copy would exceed the storage quota",
        arguments: [(size: 8 << 30, exportSize: nil), (size: 1 << 30, exportSize: 12 << 30)]
            as [(size: Int64, exportSize: Int64?)])
    func exportRespectsStorageQuota(size: Int64, exportSize: Int64?) async throws {
        try await withSnapshotTestApp { app, user, project, sandbox, token in
            let agentId = try await placeOnCapableAgent(app: app, sandbox: sandbox)
            let snapshot = SandboxSnapshot(
                name: "too-big-to-export",
                sandboxID: sandbox.id!,
                projectID: sandbox.$project.id,
                environment: sandbox.environment,
                agentId: agentId,
                createdByID: user.id!)
            snapshot.status = .ready
            // Object storage gets the whole disk, however little of it is used.
            snapshot.applyCapturedFacts(
                ObservedSnapshotFacts(sizeBytes: size, exportSizeBytes: exportSize))
            try await snapshot.save(on: app.db)

            // A pool with room for the on-agent copy already counted, but not
            // for a second one in object storage.
            let quota = ResourceQuota(
                name: "snapshot-storage",
                projectID: try project.requireID(),
                maxVCPUs: 64,
                maxMemory: 64 << 30,
                maxStorage: 12 << 30,
                maxVMs: 32,
                maxSandboxes: 32)
            try await quota.save(on: app.db)

            try await app.test(
                .POST,
                "/api/sandboxes/\(sandbox.id!.uuidString)/snapshots/\(snapshot.id!.uuidString)/export"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
                #expect(res.body.string.lowercased().contains("quota"))
            }
        }
    }

    @Test("Exported artifacts count as a second copy against snapshot storage")
    func exportedCopyCountsTowardStorage() async throws {
        try await withSnapshotTestApp { app, user, project, sandbox, _ in
            let snapshot = try await seedExportedSnapshot(
                app: app, user: user, sandbox: sandbox, agentId: "agent-a")
            let quota = ResourceQuota(
                name: "scope",
                projectID: try project.requireID(),
                maxVCPUs: 64,
                maxMemory: 64 << 30,
                maxStorage: 64 << 30,
                maxVMs: 32,
                maxSandboxes: 32)
            try await quota.save(on: app.db)

            let exportedBytes = (snapshot.exportedArtifacts ?? []).reduce(Int64(0)) { $0 + $1.sizeBytes }
            let scope = try await QuotaUsageAggregator.scope(of: quota, on: app.db)
            let inScope = try await QuotaUsageAggregator.snapshotStorageBytes(in: scope, on: app.db)
            #expect(inScope == (snapshot.size ?? 0) + exportedBytes)
            #expect(exportedBytes > 0)
        }
    }

    /// Other hosts trust the recorded checksums, so a host that is taken over
    /// later must not be able to swap the copy it once made.
    @Test("A finished export can't be replaced, and its host isn't asked for it again")
    func finishedExportIsFinal() async throws {
        try await withSnapshotTestApp { app, user, project, sandbox, _ in
            let holder = try await TestDataBuilder(db: app.db).createAgent(
                named: "reexport-agent", organizationScope: .organization(try #require(project.$organization.id)))
            let holderID = try holder.requireID().uuidString
            let storeRoot = NSTemporaryDirectory() + "snapshot-reexport-\(UUID().uuidString)"
            app.imageObjectStore = FilesystemImageObjectStore(rootPath: storeRoot)
            defer { try? FileManager.default.removeItem(atPath: storeRoot) }

            // The transfer route authenticates agent mTLS, whose XFCC trust
            // check needs loopback provenance — bind a real ephemeral port
            // (see artifactUploadAndDownloadRoundTripOverAgentMTLS).
            app.spireService = SPIREService(
                config: SPIREServiceConfig(enabled: true, trustDomain: "strato.local"),
                logger: app.logger, httpClient: app.client)
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let outcome: Result<Void, any Error>
            do {
                let port = try #require(
                    app.http.server.shared.localAddress?.port,
                    "HTTP server did not report a bound port")

                let snapshot = try await seedExportedSnapshot(
                    app: app, user: user, sandbox: sandbox, agentId: holderID)
                snapshot.exportDesired = true
                try await snapshot.save(on: app.db)
                // Compare stamps that both round-tripped through the
                // database: the in-memory Date carries sub-second precision
                // the datetime column truncates, so comparing it against a
                // later DB read fails spuriously.
                let seeded = try #require(await SandboxSnapshot.find(snapshot.id, on: app.db))
                let exportedAt = try #require(seeded.exportedAt)

                let path = SandboxSnapshot.artifactTransferPath(
                    sandboxId: sandbox.id!, snapshotId: snapshot.id!, kind: .memory)
                let response = try await app.client.put(
                    URI(string: "http://127.0.0.1:\(port)\(path)")
                ) { req in
                    req.headers.add(
                        name: "X-Forwarded-Client-Cert",
                        value: "URI=spiffe://strato.local/agent/reexport-agent")
                    req.body = ByteBuffer(string: "fresh-memory-bytes")
                }
                #expect(response.status == .conflict)

                let current = try #require(await SandboxSnapshot.find(snapshot.id, on: app.db))
                #expect(current.exportedAt == exportedAt)
                #expect(current.isExported)
                #expect(
                    current.exportedArtifact(for: .memory)?.sha256
                        == seeded.exportedArtifact(for: .memory)?.sha256)

                let desired = try await app.desiredStateAssembler.assemble(agentId: holderID)
                let entry = try #require(desired.snapshots.values.first { $0.kind == .sandboxSnapshot })
                #expect(!entry.hasExport)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            await app.server.shutdown()
            try outcome.get()
        }
    }
}
