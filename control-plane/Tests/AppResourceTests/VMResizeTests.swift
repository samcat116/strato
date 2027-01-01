import Testing
import Vapor
import Fluent
import VaporTesting
import StratoShared
import AppTestSupport
import SQLKit
@testable import App

private actor ConcurrentResizeRequests {
    private var cpu: Task<Void, Error>?
    private var memory: Task<Void, Error>?

    func store(cpu: Task<Void, Error>, memory: Task<Void, Error>) {
        self.cpu = cpu
        self.memory = memory
    }

    func waitForResponses() async throws {
        try await cpu?.value
        try await memory?.value
    }
}

/// Tests for online CPU growth/memory resize (issue #568): `PUT /api/vms/:id`
/// moves a VM's sizing, applying it as a desired-state change with a `resize`
/// operation while the VM runs, or by updating the persistent definition while
/// it rests. Live CPU shrink is rejected. The same endpoint carries an
/// operator's balloon target (issue #567 phase 2), which moves the guest's
/// usable memory without moving the grant it is charged for.
@Suite("VM Resize Tests", .serialized, .postgresFixture)
final class VMResizeTests {

    /// Boots a configured test app with a user, org, project and one VM sized
    /// 2 vCPU / 2 GiB with hot-add headroom to 8 vCPU / 8 GiB, plus an online
    /// agent that can receive resize operations.
    private func withResizeTestApp(
        agentArchitecture: CPUArchitecture = .x86_64,
        quotaVCPUs: Int = 32,
        quotaMemoryGB: Double = 64,
        agentAvailableCPU: Int = 32,
        agentAvailableMemory: Int64 = 64_000_000_000,
        _ test: (Application, User, VM, Project, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "resizeuser",
                email: "resize@example.com",
                displayName: "Resize User",
                isSystemAdmin: false
            )
            let org = try await builder.createOrganization(name: "Resize Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)

            let project = try await builder.createProject(
                name: "Resize Project",
                description: "Project for VM resize tests",
                organization: org
            )
            _ = try await builder.createResourceQuota(
                name: "Resize Quota",
                maxVCPUs: quotaVCPUs,
                maxMemoryGB: quotaMemoryGB,
                organization: org
            )

            let agent = try await builder.createAgent(
                named: "hv-resize-\(UUID().uuidString.prefix(8))",
                hostname: "hv.example",
                resources: AgentResources(
                    totalCPU: 32, availableCPU: agentAvailableCPU,
                    totalMemory: 64_000_000_000, availableMemory: agentAvailableMemory,
                    totalDisk: 500_000_000_000, availableDisk: 500_000_000_000
                ),
                architecture: agentArchitecture,
                lastHeartbeat: Date(),
                siteID: try await builder.placementSite(for: project).requireID(),
                organizationScope: .organization(try org.requireID()))

            agent.hypervisors.append(
                HypervisorSupport(
                    type: .appleVirtualization, available: true, accelerated: true,
                    minimumMemoryBytes: 512 << 20, maximumMemoryBytes: 32 << 30))
            try await agent.save(on: app.db)
            let vm = try await builder.createVM(name: "resize-vm", project: project)
            vm.maxCpu = 8
            vm.maxMemory = 8 * 1024 * 1024 * 1024
            vm.hypervisorId = agent.id?.uuidString
            try await vm.save(on: app.db)

            let token = try await user.generateAPIKey(on: app.db)
            try await test(app, user, vm, project, token)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    @Test(
        "A failed placement settles only at the committed smaller size", arguments: [HypervisorType.qemu, .firecracker])
    func smallerPlacement(backend: HypervisorType) async throws {
        try await withResizeTestApp { app, _, vm, _, token in
            let host = try #require(vm.hypervisorId.flatMap(UUID.init(uuidString:)))
            let id = try vm.requireID()
            vm.hypervisorType = backend
            vm.cpu = 4
            vm.generation = 1
            vm.setDesiredStatus(.shutdown)
            vm.setStatus(.error)
            vm.failedGeneration = 1
            vm.lastError = "create failed"
            try await vm.save(on: app.db)
            func footprint(_ bytes: Int64) -> Int64 {
                WorkloadMemoryReservation.vm(
                    memoryBytes: bytes, maxMemoryBytes: vm.maxMemory, hypervisorType: backend,
                    architecture: .x86_64
                ).effectiveBytes
            }
            let amount = ReservationAmounts(cpu: 4, memory: footprint(vm.memory), disk: vm.disk)
            let volume = UUID()
            try await app.db.transaction { tx in
                let placed = try await ResourceAdmissionService.stagePlacement(
                    .init(kind: .vm, workloadID: id, generation: 1, bootVolumeID: volume, amount: amount),
                    agentID: host, on: tx)
                #expect(placed)
            }
            let gib: Int64 = 1 << 30
            try await put(app, vm, token: token, body: ["cpu": 2, "memory": gib]) { response in
                #expect(response.status == .ok, "\(response.body.string)")
            }
            let resized = try #require(try await VM.find(id, on: app.db))
            #expect(resized.generation == 2 && resized.cpu == 2 && resized.memory == gib)
            let boot = UUID(), session = UUID()
            func send(
                _ sequence: Int64, generation: Int64 = 2, cpu: Int = 2, bytes: Int64? = nil,
                legacy: Bool = false, failed: Bool = false, disk: Bool = false
            ) async throws -> PlacementCommitment? {
                var entry = ObservedVMState(vmId: id, status: .shutdown, observedGeneration: generation)
                let used = bytes ?? footprint(gib)
                if !legacy {
                    entry.accountedCpuMicroUnits = Int64(cpu) * 1_000_000
                    entry.accountedMemoryBytes = used
                }
                if failed { entry.failedGeneration = generation }
                var local = ObservedVolumeState(volumeId: volume, present: true, observedGeneration: 1)
                local.accountedDiskBytes = amount.disk
                let memory = HostMemoryAccounting(
                    physicalBytes: 64 * gib, hostReservedBytes: 0, workloadEffectiveBytes: used)
                let report = ObservedStateReport(
                    agentId: host.uuidString, vms: [entry],
                    resources: .init(
                        totalCPU: 32, availableCPU: 32 - cpu, totalMemory: memory.physicalBytes,
                        availableMemory: memory.remainingAllocatableBytes, totalDisk: 500 * gib,
                        availableDisk: 500 * gib - (disk ? amount.disk : 0), memoryAccounting: memory,
                        availableCPUMicroUnits: Int64(32 - cpu) * 1_000_000),
                    resourceEnforcement: .init(
                        agentBootID: boot, sequence: sequence, sampledAt: Date(), inventoryComplete: true,
                        acknowledgements: []),
                    volumes: disk ? [local] : [])
                let outcome = try await ResourceAdmissionService.accept(
                    report, agentID: host, sessionID: session, inventoryComplete: true, on: app.db)
                guard case .accepted = outcome else { Issue.record("Report refused"); return nil }
                return try await AgentResourceAdmission.find(host, on: app.db)?.state.placements?.first
            }
            #expect(try await send(1, generation: 1)?.promised == amount)
            #expect(try await send(2, generation: 3)?.promised == amount)
            #expect(try await send(3, legacy: true)?.uncovered == amount)
            #expect(try await send(4, failed: true)?.promised == amount)
            #expect(try await send(5, cpu: 1)?.promised == amount)
            #expect(try await send(6, bytes: footprint(gib) - 1)?.promised == amount)
            let settled = try #require(try await send(7))
            #expect(settled.promised == ReservationAmounts(memory: 0, disk: amount.disk))
            #expect(settled.uncovered == settled.promised)
            #expect(try await send(8, disk: true) == nil)
        }
    }

    private func running(_ vm: VM, on db: any Database) async throws {
        vm.setStatus(.running)
        vm.setFixtureDesiredStatus(.running)
        try await vm.save(on: db)
    }

    private func put(
        _ app: Application, _ vm: VM, token: String, body: [String: Any],
        idempotencyKey: String? = nil,
        _ assertions: (TestingHTTPResponse) throws -> Void
    ) async throws {
        try await app.test(.PUT, "/api/vms/\(vm.id!)") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            if let idempotencyKey {
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: idempotencyKey)
            }
            req.headers.contentType = .json
            req.body = ByteBuffer(data: try JSONSerialization.data(withJSONObject: body))
        } afterResponse: { res in
            try assertions(res)
        }
    }

    /// Holds the VM row lock until both endpoint requests have read their
    /// initial snapshot and are waiting at `lockAndRefresh`. Releasing the
    /// transaction then guarantees the stale-snapshot interleaving STR-302
    /// reproduces instead of relying on task scheduling to happen to expose it.
    private func putDisjointSizingUpdatesAtLockBoundary(
        _ app: Application, _ vm: VM, token: String, expectedStatus: HTTPResponseStatus,
        statusBeforeUnlock: VMStatus? = nil
    ) async throws {
        let databaseName = try #require(app.storage[TestDatabaseNameKey.self])
        let lockObserver = try await Application.makeForTesting(
            database: databaseName, owningDatabase: false)
        do {
            let observerSQL = try #require(lockObserver.db as? any SQLDatabase)
            let vmID = try vm.requireID()
            let requests = ConcurrentResizeRequests()
            try await lockObserver.db.transaction { db in
                let sql = try #require(db as? any SQLDatabase)
                try await sql.raw(
                    "SELECT id FROM vms WHERE id = \(bind: vmID) FOR UPDATE"
                ).run()

                let cpuRequest = Task {
                    _ = try await app.test(.PUT, "/api/vms/\(vmID)") { req in
                        req.headers.bearerAuthorization = BearerAuthorization(token: token)
                        req.headers.contentType = .json
                        req.body = ByteBuffer(
                            data: try JSONSerialization.data(withJSONObject: ["cpu": 4]))
                    } afterResponse: { res in
                        #expect(res.status == expectedStatus)
                    }
                }
                let memoryRequest = Task {
                    _ = try await app.test(.PUT, "/api/vms/\(vmID)") { req in
                        req.headers.bearerAuthorization = BearerAuthorization(token: token)
                        req.headers.contentType = .json
                        req.body = ByteBuffer(
                            data: try JSONSerialization.data(withJSONObject: [
                                "memory": Int64(4 * 1024 * 1024 * 1024)
                            ]))
                    } afterResponse: { res in
                        #expect(res.status == expectedStatus)
                    }
                }
                await requests.store(cpu: cpuRequest, memory: memoryRequest)

                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                while true {
                    let waiting =
                        try await observerSQL.raw(
                            """
                            SELECT COUNT(*)::int AS count
                            FROM pg_stat_activity
                            WHERE datname = current_database()
                              AND wait_event_type = 'Lock'
                              AND query ILIKE '%FOR UPDATE%'
                            """
                        ).first(decodingColumn: "count", as: Int.self) ?? 0
                    if waiting >= 2 { break }
                    guard ContinuousClock.now < deadline else {
                        cpuRequest.cancel()
                        memoryRequest.cancel()
                        throw Abort(
                            .internalServerError,
                            reason: "Concurrent resize requests did not reach the VM row lock")
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                if let statusBeforeUnlock {
                    try await sql.raw(
                        "UPDATE vms SET status = \(bind: statusBeforeUnlock.protocolValue) WHERE id = \(bind: vmID)"
                    ).run()
                }
            }

            try await requests.waitForResponses()
            try await lockObserver.asyncShutdown()
        } catch {
            try? await lockObserver.asyncShutdown()
            throw error
        }
    }

    // MARK: - Metadata-only updates keep their 200

    /// Absence and null are different requests: a rename must not silently
    /// deflate a guest that an operator deliberately squeezed.
    @Test("A rename still answers 200 with the VM and leaves its generation and balloon target alone")
    func renameUnchanged() async throws {
        try await withResizeTestApp { app, _, vm, _, token in
            let oneGB = Int64(1024 * 1024 * 1024)
            vm.balloonTarget = oneGB
            try await vm.save(on: app.db)
            func rename(to name: String) async throws {
                try await put(app, vm, token: token, body: ["name": name]) { res in
                    #expect(res.status == .ok)
                    let detail = try res.content.decode(VMDetailResponse.self)
                    #expect(detail.name == name)
                    #expect(detail.cpu == 2)
                }
                let refreshed = try #require(try await VM.find(vm.id, on: app.db))
                #expect(refreshed.generation == vm.generation)
                #expect(refreshed.balloonTarget == oneGB)
            }

            try await rename(to: "renamed-at-rest")
            try await running(vm, on: app.db)
            try await rename(to: "renamed-while-running")
        }
    }

    @Test("Apple resize rejects invalid memory and balloon targets without mutating sizing or generation")
    func appleSizingRejected() async throws {
        try await withResizeTestApp { app, _, vm, project, token in
            vm.hypervisorType = .appleVirtualization
            vm.status = .shutdown
            try await vm.save(on: app.db)
            let refusals: [(field: String, bytes: Int64, reason: String)] = [
                ("memory", 511 << 20, "Apple Virtualization memory"),
                ("memory", (512 << 20) + 1, "Apple Virtualization memory"),
                ("memory", 33 << 30, "Apple Virtualization memory"),
                ("balloonTarget", 1 << 30, "does not support balloon targets"),
            ]
            for (field, bytes, reason) in refusals {
                let name: Comment = "\(field) \(bytes)"
                try await expectAppleResizeUnchanged(app, vm, project: project, name) {
                    try await self.put(app, vm, token: token, body: [field: bytes]) { res in
                        #expect(res.status == .badRequest, name)
                        #expect(res.body.string.contains(reason), name)
                    }
                }
            }
        }
    }

    @Test("Native Apple resize refuses every state but created and shutdown")
    func appleResizeStateGuard() async throws {
        try await withResizeTestApp { app, _, vm, project, token in
            vm.hypervisorType = .appleVirtualization
            for status in VMStatus.knownCases where status != .created && status != .shutdown {
                vm.status = status
                try await vm.save(on: app.db)
                let name: Comment = "\(status)"
                try await expectAppleResizeUnchanged(app, vm, project: project, name) {
                    try await self.put(
                        app, vm, token: token, body: ["cpu": 12, "memory": Int64(16 * 1024 * 1024 * 1024)]
                    ) { res in
                        #expect(res.status == .unprocessableEntity, name)
                        #expect(res.body.string.contains("Shut down"), name)
                    }
                }
            }
        }
    }

    @Test("Native Apple resize is accepted at rest", arguments: [VMStatus.created, .shutdown])
    func appleResizeAtRest(status: VMStatus) async throws {
        try await withResizeTestApp { app, _, vm, _, token in
            vm.hypervisorType = .appleVirtualization
            vm.status = status
            try await vm.save(on: app.db)
            let sixteenGB = Int64(16 * 1024 * 1024 * 1024)
            try await put(app, vm, token: token, body: ["cpu": 12, "memory": sixteenGB]) { res in
                #expect(res.status == .ok)
            }
            let resized = try #require(try await VM.find(vm.requireID(), on: app.db))
            #expect(resized.cpu == 12)
            #expect(resized.memory == sixteenGB)
            #expect(resized.maxCpu == 12)
            #expect(resized.maxMemory == sixteenGB)
            #expect(resized.generation > vm.generation)
        }
    }

    @Test("Native Apple resize rejects a state change while waiting for the row lock")
    func appleResizeRevalidatesLockedState() async throws {
        try await withResizeTestApp { app, _, vm, project, token in
            vm.hypervisorType = .appleVirtualization
            vm.status = .shutdown
            try await vm.save(on: app.db)
            try await expectAppleResizeUnchanged(app, vm, project: project) {
                try await self.putDisjointSizingUpdatesAtLockBoundary(
                    app, vm, token: token, expectedStatus: .unprocessableEntity, statusBeforeUnlock: .error)
            }
            #expect(try await VM.find(vm.id, on: app.db)?.status == .error)
        }
    }

    private func expectAppleResizeUnchanged(
        _ app: Application, _ vm: VM, project: Project, _ comment: Comment? = nil,
        request: () async throws -> Void
    ) async throws {
        let quotasBefore = try await QuotaEnforcementService.applicableQuotas(
            for: project, environment: vm.environment, on: app.db)
        let quotaBefore = try #require(quotasBefore.first)
        let admissionsBefore = try await AgentResourceAdmission.query(on: app.db).all()
        let claimsBefore = admissionsBefore.flatMap { $0.state.pending.map(\.reservationID) }.sorted()
        let agentID = try #require(vm.hypervisorId)
        let reservationsBefore = await app.coordination.activeReservations(agentIds: [agentID])[agentID] ?? .zero
        try await request()
        let unchanged = try #require(try await VM.find(vm.requireID(), on: app.db))
        #expect(unchanged.cpu == vm.cpu, comment)
        #expect(unchanged.memory == vm.memory, comment)
        #expect(unchanged.balloonTarget == vm.balloonTarget, comment)
        #expect(unchanged.maxCpu == vm.maxCpu, comment)
        #expect(unchanged.maxMemory == vm.maxMemory, comment)
        #expect(unchanged.generation == vm.generation, comment)
        #expect(unchanged.admittedReservation == vm.admittedReservation, comment)
        #expect(unchanged.resourceClass == vm.resourceClass, comment)
        let quotasAfter = try await QuotaEnforcementService.applicableQuotas(
            for: project, environment: vm.environment, on: app.db)
        let quotaAfter = try #require(quotasAfter.first)
        #expect(quotaAfter.reservedVCPUs == quotaBefore.reservedVCPUs, comment)
        #expect(quotaAfter.reservedMemory == quotaBefore.reservedMemory, comment)
        let admissionsAfter = try await AgentResourceAdmission.query(on: app.db).all()
        #expect(admissionsAfter.count == admissionsBefore.count, comment)
        #expect(admissionsAfter.flatMap { $0.state.pending.map(\.reservationID) }.sorted() == claimsBefore, comment)
        let reservationsAfter = await app.coordination.activeReservations(agentIds: [agentID])[agentID] ?? .zero
        #expect(reservationsAfter.cpuMicroUnits == reservationsBefore.cpuMicroUnits, comment)
        #expect(reservationsAfter.memory == reservationsBefore.memory, comment)
        #expect(reservationsAfter.disk == reservationsBefore.disk, comment)
    }

    // MARK: - Resting VM

    @Test("Resizing a stopped VM records the desired sizing and raises the ceilings")
    func stoppedResizeRecordsDesiredSizing() async throws {
        try await withResizeTestApp { app, _, vm, _, token in
            let sixteenGB = Int64(16 * 1024 * 1024 * 1024)
            try await put(app, vm, token: token, body: ["cpu": 12, "memory": sixteenGB]) { res in
                #expect(res.status == .ok)
                let detail = try res.content.decode(VMDetailResponse.self)
                #expect(detail.cpu == 12)
                #expect(detail.memory == sixteenGB)
                #expect(!detail.conditions.converged)
                #expect(
                    detail.conditions.targetGeneration
                        > detail.conditions.observedGeneration
                )
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(refreshed.cpu == 12)
            #expect(refreshed.memory == sixteenGB)
            // A stopped VM re-spawns from the new spec, so its ceilings move with it.
            #expect(refreshed.maxCpu == 12)
            #expect(refreshed.maxMemory == sixteenGB)
            #expect(refreshed.generation > vm.generation)

            // The legacy 200 response does not create a mutation deadline. The
            // generation still reaches the agent, which must update its stopped
            // definition before it advances observedGeneration (STR-248).
            #expect(refreshed.convergenceDeadline == nil)
        }
    }

    @Test("Idempotency keys replay metadata and stopped-resize 200 responses")
    func synchronousUpdatesReplay() async throws {
        try await withResizeTestApp { app, _, vm, project, token in
            let renameKey = UUID().uuidString
            for _ in 0..<2 {
                try await put(
                    app, vm, token: token, body: ["name": "renamed"],
                    idempotencyKey: renameKey
                ) { res in
                    #expect(res.status == .ok)
                    let detail = try res.content.decode(VMDetailResponse.self)
                    #expect(detail.name == "renamed")
                }
            }

            let resizeKey = UUID().uuidString
            try await put(
                app, vm, token: token, body: ["cpu": 6], idempotencyKey: resizeKey
            ) { res in
                #expect(res.status == .ok)
            }
            let firstGeneration = try #require(
                try await VM.find(vm.id, on: app.db)?.generation)

            try await put(
                app, vm, token: token, body: ["cpu": 6], idempotencyKey: resizeKey
            ) { res in
                #expect(res.status == .ok)
                let detail = try res.content.decode(VMDetailResponse.self)
                #expect(detail.cpu == 6)
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(refreshed.generation == firstGeneration)
            let quotas = try await QuotaEnforcementService.applicableQuotas(
                for: project, environment: vm.environment, on: app.db)
            #expect(try #require(quotas.first).reservedVCPUs == 6)
            let claims = try await IdempotencyKey.query(on: app.db).all()
            #expect(claims.count == 2)
            #expect(claims.allSatisfy { $0.responseStatus == 200 && $0.responseBody != nil })
        }
    }

    // MARK: - Running VM

    @Test("Placed resize accepts an exact fit")
    func placedExactFit() async throws {
        try await withResizeTestApp(agentAvailableCPU: 4) { app, _, vm, _, token in
            try await running(vm, on: app.db)
            try await put(app, vm, token: token, body: ["cpu": 6]) { res in
                #expect(res.status == .accepted)
            }
        }
    }

    @Test("Placed resize rejects CPU shortage without changing sizing, generation, or quota")
    func placedCPUShortage() async throws {
        try await withResizeTestApp(agentAvailableCPU: 3) { app, _, vm, project, token in
            try await running(vm, on: app.db)
            let generation = vm.generation
            let quotasBefore = try await QuotaEnforcementService.applicableQuotas(
                for: project, environment: vm.environment, on: app.db)
            let reservedBefore = try #require(quotasBefore.first).reservedVCPUs

            try await put(app, vm, token: token, body: ["cpu": 6]) { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("Agent `hv-resize-"))
                #expect(res.body.string.contains("4 additional vCPUs"))
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(refreshed.cpu == 2)
            #expect(refreshed.generation == generation)
            let quotasAfter = try await QuotaEnforcementService.applicableQuotas(
                for: project, environment: vm.environment, on: app.db)
            #expect(try #require(quotasAfter.first).reservedVCPUs == reservedBefore)
        }
    }

    @Test("Placed resize subtracts active placement reservations")
    func activePlacementReservation() async throws {
        try await withResizeTestApp(agentAvailableCPU: 4) { app, _, vm, _, token in
            try await running(vm, on: app.db)
            let agentID = try #require(vm.hypervisorId)
            #expect(
                await app.coordination.reserveCapacity(
                    agentId: agentID, vmId: UUID().uuidString,
                    amounts: ReservationAmounts(cpu: 2, memory: 0, disk: 0),
                    capacity: ReservationAmounts(cpu: 4, memory: 64_000_000_000, disk: 0)))

            try await put(app, vm, token: token, body: ["cpu": 6]) { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("after active placements"))
            }
        }
    }

    @Test("Stopped QEMU growth beyond reserved headroom needs new host capacity")
    func stoppedQEMUBeyondHeadroom() async throws {
        try await withResizeTestApp(agentAvailableMemory: 1024 * 1024 * 1024) {
            app, _, vm, _, token in
            try await put(
                app, vm, token: token,
                body: ["memory": Int64(10 * 1024 * 1024 * 1024)]
            ) { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("2 GiB additional memory"))
            }
        }
    }

    @Test("Stopped QEMU resize charges arm64 headroom that was too small to realize")
    func stoppedQEMUUnrealizedHeadroom() async throws {
        try await withResizeTestApp(
            agentArchitecture: .arm64,
            agentAvailableMemory: 0
        ) { app, _, vm, project, token in
            let gib: Int64 = 1024 * 1024 * 1024
            let requested = gib + 256 * 1024 * 1024
            vm.memory = gib
            vm.maxMemory = requested
            try await vm.save(on: app.db)
            let generation = vm.generation
            let quotasBefore = try await QuotaEnforcementService.applicableQuotas(
                for: project, environment: vm.environment, on: app.db)
            let reservedBefore = try #require(quotasBefore.first).reservedMemory

            try await put(app, vm, token: token, body: ["memory": requested]) { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("256 MiB additional memory"))
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(refreshed.memory == gib)
            #expect(refreshed.maxMemory == requested)
            #expect(refreshed.generation == generation)
            let quotasAfter = try await QuotaEnforcementService.applicableQuotas(
                for: project, environment: vm.environment, on: app.db)
            #expect(try #require(quotasAfter.first).reservedMemory == reservedBefore)
        }
    }

    @Test("ARM QEMU memory shrink passes when alignment would make the reservation look larger")
    func armQEMUShrinkOnFullHost() async throws {
        try await withResizeTestApp(
            agentArchitecture: .arm64,
            agentAvailableMemory: 0
        ) { app, _, vm, _, token in
            let gib: Int64 = 1024 * 1024 * 1024
            vm.memory = gib + 768 * 1024 * 1024
            vm.maxMemory = 2 * gib
            try await vm.save(on: app.db)

            try await put(app, vm, token: token, body: ["memory": gib]) { res in
                #expect(res.status == .ok)
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(refreshed.memory == gib)
        }
    }

    @Test("Non-QEMU memory growth compares current and requested grants")
    func nonQEMUMemoryShortage() async throws {
        try await withResizeTestApp(agentAvailableMemory: 1024 * 1024 * 1024) {
            app, _, vm, _, token in
            vm.hypervisorType = .firecracker
            try await vm.save(on: app.db)
            try await put(
                app, vm, token: token,
                body: ["memory": Int64(4 * 1024 * 1024 * 1024)]
            ) { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("A running memory shrink passes on a full host")
    func memoryShrinkOnFullHost() async throws {
        try await withResizeTestApp(agentAvailableCPU: 0, agentAvailableMemory: 0) {
            app, _, vm, _, token in
            try await running(vm, on: app.db)
            try await put(
                app, vm, token: token,
                body: ["memory": Int64(1024 * 1024 * 1024)]
            ) { res in
                #expect(res.status == .accepted)
            }
        }
    }

    @Test("A running vCPU shrink is rejected without changing convergence, sizing, or quota")
    func runningVCPUShrinkRejected() async throws {
        try await withResizeTestApp { app, _, vm, project, token in
            try await running(vm, on: app.db)
            // Model a live count the agent has confirmed, so the control plane
            // can distinguish this from a smaller replacement for a pending
            // growth request.
            vm.observedGeneration = vm.generation
            try await vm.save(on: app.db)
            let generationBefore = vm.generation
            let observedBefore = vm.observedGeneration
            let conditionsBefore = vm.conditions
            let quotasBefore = try await QuotaEnforcementService.applicableQuotas(
                for: project, environment: vm.environment, on: app.db)
            let reservedBefore = try #require(quotasBefore.first).reservedVCPUs

            try await put(app, vm, token: token, body: ["cpu": 1]) { res in
                #expect(res.status == .unprocessableEntity)
                #expect(res.body.string.contains("live vCPU unplug is not supported"))
                #expect(res.body.string.contains("Stop the VM, resize it, then start it again"))
                #expect(res.body.string.contains("no resize was recorded"))
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(refreshed.cpu == 2)
            #expect(refreshed.generation == generationBefore)
            #expect(refreshed.observedGeneration == observedBefore)
            #expect(refreshed.conditions == conditionsBefore)
            #expect(refreshed.convergenceDeadline == nil)
            let quotasAfter = try await QuotaEnforcementService.applicableQuotas(
                for: project, environment: vm.environment, on: app.db)
            #expect(try #require(quotasAfter.first).reservedVCPUs == reservedBefore)
        }
    }

    @Test("Unplaced stopped VM relies on placement instead of one host snapshot")
    func unplacedStoppedVM() async throws {
        try await withResizeTestApp(agentAvailableCPU: 0, agentAvailableMemory: 0) {
            app, _, vm, _, token in
            vm.hypervisorId = nil
            try await vm.save(on: app.db)
            try await put(app, vm, token: token, body: ["cpu": 12]) { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("Resizing a running VM returns 202 with the VM and bumps the generation")
    func runningResizeAccepted() async throws {
        try await withResizeTestApp { app, _, vm, _, token in
            try await running(vm, on: app.db)
            let generationBefore = vm.generation

            try await put(app, vm, token: token, body: ["cpu": 6]) { res in
                #expect(res.status == .accepted)
                let body = try res.content.decode(AcceptedMutation<VMDetailResponse>.self)
                #expect(body.resource.id == vm.id)
                #expect(body.resource.cpu == 6)
                #expect(body.targetGeneration == body.resource.conditions.targetGeneration)
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(refreshed.cpu == 6)
            // A resize is a spec change, not a power-state change.
            #expect(refreshed.desiredStatus == .running)
            #expect(refreshed.generation > generationBefore)
        }
    }

    @Test("Growing a running VM past its vCPU or memory ceiling is a 422 naming the restart")
    func beyondCeilingRejected() async throws {
        try await withResizeTestApp { app, _, vm, _, token in
            try await running(vm, on: app.db)

            try await put(app, vm, token: token, body: ["cpu": 12]) { res in
                #expect(res.status == .unprocessableEntity)
                #expect(res.body.string.contains("restart"))
            }
            try await put(app, vm, token: token, body: ["memory": Int64(32 * 1024 * 1024 * 1024)]) { res in
                #expect(res.status == .unprocessableEntity)
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(refreshed.cpu == 2)
            #expect(refreshed.memory == Int64(2 * 1024 * 1024 * 1024))
        }
    }

    @Test("A resize that would exceed the project's quota is refused")
    func quotaEnforcedOnGrowth() async throws {
        try await withResizeTestApp(quotaVCPUs: 4) { app, _, vm, _, token in
            try await running(vm, on: app.db)

            try await put(app, vm, token: token, body: ["cpu": 6]) { res in
                #expect(res.status == .forbidden)
                #expect(res.body.string.lowercased().contains("quota"))
            }

            let refreshed = try await VM.find(vm.id, on: app.db)
            #expect(refreshed?.cpu == 2)
        }
    }

    @Test("A stopped vCPU shrink credits the quota back")
    func stoppedShrinkReleasesQuota() async throws {
        try await withResizeTestApp { app, _, vm, project, token in
            try await put(app, vm, token: token, body: ["cpu": 1]) { res in
                #expect(res.status == .ok)
            }

            let quotas = try await QuotaEnforcementService.applicableQuotas(
                for: project, environment: vm.environment, on: app.db)
            let quota = try #require(quotas.first)
            #expect(quota.reservedVCPUs == 1)
        }
    }

    @Test("A start winning the VM lock prevents a stopped resize from widening live ceilings")
    func startWinsResizeRace() async throws {
        try await withResizeTestApp { app, _, vm, _, token in
            vm.maxCpu = vm.cpu
            vm.maxMemory = vm.memory
            try await vm.save(on: app.db)
            try await putDisjointSizingUpdatesAtLockBoundary(
                app, vm, token: token, expectedStatus: .conflict, statusBeforeUnlock: .running)
            let stored = try #require(try await VM.find(vm.id, on: app.db))
            #expect(stored.cpu == vm.cpu)
            #expect(stored.memory == vm.memory)
            #expect(stored.maxCpu == vm.maxCpu)
            #expect(stored.maxMemory == vm.maxMemory)
            #expect(stored.generation == vm.generation)
        }
    }

    @Test("A pending start protects spawn ceilings before the running report")
    func startAwaitingObservation() async throws {
        try await withResizeTestApp { app, _, vm, _, token in
            vm.setFixtureDesiredStatus(.running)
            try await vm.save(on: app.db)
            try await put(app, vm, token: token, body: ["cpu": vm.maxCpu + 1]) { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("Concurrent partial updates preserve disjoint sizing and quota on a stopped VM")
    func stoppedDisjointPartialUpdatesMerge() async throws {
        try await withResizeTestApp { app, _, vm, project, token in
            vm.maxCpu = vm.cpu
            vm.maxMemory = vm.memory
            try await vm.save(on: app.db)
            try await putDisjointSizingUpdatesAtLockBoundary(
                app, vm, token: token, expectedStatus: .ok)

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            let quota = try #require(
                try await QuotaEnforcementService.applicableQuotas(
                    for: project, environment: vm.environment, on: app.db
                ).first)
            #expect(refreshed.cpu == 4)
            #expect(refreshed.memory == 4 * 1024 * 1024 * 1024)
            #expect(refreshed.maxCpu == refreshed.cpu)
            #expect(refreshed.maxMemory == refreshed.memory)
            #expect(quota.reservedVCPUs == refreshed.cpu)
            #expect(quota.reservedMemory == refreshed.memory)
        }
    }

    @Test("Concurrent partial updates preserve disjoint sizing and quota on a running VM")
    func runningDisjointPartialUpdatesMerge() async throws {
        try await withResizeTestApp { app, _, vm, project, token in
            try await running(vm, on: app.db)
            try await putDisjointSizingUpdatesAtLockBoundary(
                app, vm, token: token, expectedStatus: .accepted)

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            let quota = try #require(
                try await QuotaEnforcementService.applicableQuotas(
                    for: project, environment: vm.environment, on: app.db
                ).first)
            #expect(refreshed.cpu == 4)
            #expect(refreshed.memory == 4 * 1024 * 1024 * 1024)
            #expect(quota.reservedVCPUs == refreshed.cpu)
            #expect(quota.reservedMemory == refreshed.memory)
        }
    }

    @Test("Two overlapping resizes charge quota once each, against the committed sizing")
    func overlappingResizesChargeQuotaCorrectly() async throws {
        try await withResizeTestApp { app, _, vm, project, token in
            try await running(vm, on: app.db)

            // The "operation already pending" mutex is gone (STR-147), so
            // nothing refuses the second resize. What replaces it is the row
            // lock the resize takes inside its own transaction: the loser
            // recomputes its delta against the winner's committed sizing rather
            // than against the stale value it read before the request.
            let vmID = try vm.requireID()
            try await withThrowingTaskGroup(of: Void.self) { group in
                for cpu in [4, 6] {
                    group.addTask {
                        try await app.test(.PUT, "/api/vms/\(vmID)") { req in
                            req.headers.bearerAuthorization = BearerAuthorization(token: token)
                            req.headers.contentType = .json
                            req.body = ByteBuffer(
                                data: try JSONSerialization.data(withJSONObject: ["cpu": cpu]))
                        } afterResponse: { res in
                            #expect(res.status == .accepted)
                        }
                    }
                }
                try await group.waitForAll()
            }

            // Whichever landed last owns the sizing, and the project is charged
            // exactly the difference from the VM's original 2 vCPUs — never
            // both deltas computed from the same base.
            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            let quotas = try await QuotaEnforcementService.applicableQuotas(
                for: project, environment: vm.environment, on: app.db)
            let quota = try #require(quotas.first)
            #expect(quota.reservedVCPUs == refreshed.cpu)
        }
    }

    @Test("A smaller pending growth supersedes a larger one instead of becoming a shrink")
    func pendingGrowthRemainsLastWriterWins() async throws {
        try await withResizeTestApp { app, _, vm, project, token in
            try await running(vm, on: app.db)
            vm.observedGeneration = vm.generation
            try await vm.save(on: app.db)

            try await put(app, vm, token: token, body: ["cpu": 6]) { res in
                #expect(res.status == .accepted)
            }
            let first = try #require(try await VM.find(vm.id, on: app.db))
            #expect(first.cpu == 6)
            #expect(!first.conditions.converged)

            // The confirmed runtime is still 2 vCPUs. Although the desired
            // column now says 6, replacing that pending request with 4 remains
            // growth and keeps ResourceMutation's last-writer-wins behavior.
            try await put(app, vm, token: token, body: ["cpu": 4]) { res in
                #expect(res.status == .accepted)
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            let quotas = try await QuotaEnforcementService.applicableQuotas(
                for: project, environment: vm.environment, on: app.db)
            #expect(refreshed.cpu == 4)
            #expect(try #require(quotas.first).reservedVCPUs == 4)
        }
    }

    // MARK: - Balloon targets (issue #567 phase 2)

    @Test("Setting a balloon target on a running VM returns 202 and leaves the grant alone")
    func balloonTargetOnRunningVM() async throws {
        try await withResizeTestApp { app, _, vm, project, token in
            try await running(vm, on: app.db)
            let generationBefore = vm.generation
            let oneGB = Int64(1024 * 1024 * 1024)

            try await put(app, vm, token: token, body: ["balloonTarget": oneGB]) { res in
                #expect(res.status == .accepted)
                let body = try res.content.decode(AcceptedMutation<VMDetailResponse>.self)
                #expect(body.resource.balloonTarget == oneGB)
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(refreshed.balloonTarget == oneGB)
            // The grant — and so the quota charge — is untouched: reclaim is
            // opportunistic, the memory is still committed to this VM.
            #expect(refreshed.memory == vm.memory)
            #expect(refreshed.generation > generationBefore)

            let quotas = try await QuotaEnforcementService.applicableQuotas(
                for: project, environment: vm.environment, on: app.db)
            let quota = try #require(quotas.first)
            #expect(quota.reservedVCPUs == 2)
        }
    }

    @Test("Clearing a balloon target with an explicit null hands the grant back")
    func balloonTargetCleared() async throws {
        try await withResizeTestApp { app, _, vm, _, token in
            vm.balloonTarget = 1024 * 1024 * 1024
            try await vm.save(on: app.db)
            try await running(vm, on: app.db)

            try await put(app, vm, token: token, body: ["balloonTarget": NSNull()]) { res in
                #expect(res.status == .accepted)
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(refreshed.balloonTarget == nil)
        }
    }

    @Test("A VM reports the environment and the headroom it was created with")
    func detailReportsEnvironmentAndCeilings() async throws {
        try await withResizeTestApp { app, _, vm, _, token in
            vm.environment = "staging"
            try await vm.save(on: app.db)

            try await app.test(.GET, "/api/vms/\(try vm.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                let detail = try res.content.decode(VMDetailResponse.self)
                #expect(detail.environment == "staging")
                #expect(detail.maxCpu == vm.maxCpu)
                #expect(detail.maxMemory == vm.maxMemory)
            }
        }
    }

    @Test("A balloon target on a stopped VM is a plain edit the next boot applies")
    func balloonTargetOnStoppedVM() async throws {
        try await withResizeTestApp { app, _, vm, _, token in
            let oneGB = Int64(1024 * 1024 * 1024)

            try await put(app, vm, token: token, body: ["balloonTarget": oneGB]) { res in
                #expect(res.status == .ok)
                let detail = try res.content.decode(VMDetailResponse.self)
                #expect(detail.balloonTarget == oneGB)
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(refreshed.balloonTarget == oneGB)
            #expect(refreshed.generation > vm.generation)
        }
    }

    @Test("A balloon target above the VM's memory or below the survivable floor is a 400")
    func balloonTargetOutOfRangeRejected() async throws {
        try await withResizeTestApp { app, _, vm, _, token in
            try await running(vm, on: app.db)

            try await put(app, vm, token: token, body: ["balloonTarget": Int64(10 * 1024 * 1024 * 1024)]) { res in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("the VM's memory"))
            }
            try await put(app, vm, token: token, body: ["balloonTarget": 1024]) { res in
                #expect(res.status == .badRequest)
            }

            let refreshed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(refreshed.balloonTarget == nil)
        }
    }

}
