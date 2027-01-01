import AppTestSupport
import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// Burstable VMs through the API: placement and growth priced by the class, and
/// the pressure gate in front of both.
@Suite("Burstable workloads", .serialized, .postgresFixture)
struct BurstableWorkloadTests {
    private struct Fixture {
        let app: Application
        let project: Project
        let image: Image
        let site: Site
        let agentID: UUID
        let token: String
    }

    private static let gib: Int64 = 1 << 30

    /// One organization with one site and one QEMU host that has a single free CPU.
    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "burst", email: "burst@example.test")
            let org = try await builder.createOrganization(name: "Burst Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)
            let project = try await builder.createProject(name: "Burst", description: "p", organization: org)
            try await builder.createNetwork(name: "default", project: project)
            let image = try await builder.createImage(project: project, uploadedBy: user)
            let site = try await builder.placementSite(for: project)
            let agentID = try await builder.registerAgent(
                on: app, named: "burst-host",
                resources: AgentResources(
                    totalCPU: 16, availableCPU: 1, totalMemory: 64 * Self.gib, availableMemory: 64 * Self.gib,
                    totalDisk: 1 << 40, availableDisk: 1 << 40),
                metadataServiceCapable: true, siteID: try site.requireID(),
                organizationScope: .organization(try org.requireID()))
            let fixture = Fixture(
                app: app, project: project, image: image, site: site,
                agentID: try #require(UUID(uuidString: agentID)), token: try await user.generateAPIKey(on: app.db))
            try await report(fixture)
            try await test(fixture)
        }
    }

    /// What a heartbeat would leave on the agent's row.
    private func report(_ f: Fixture, cpuPressure: Double = 0) async throws {
        func signal(_ average10: Double) -> PressureStallTelemetry {
            .available(
                some: .init(average10: average10, average60: 0, average300: 0, totalMicroseconds: 0), full: nil)
        }
        let agent = try #require(try await Agent.find(f.agentID, on: f.app.db))
        let now = try await ClusterClock.read(on: f.app.db).date
        agent.resourceClassEnforcement = [
            .init(
                backend: .qemuVM, controllersDelegated: true, stableOwnership: true,
                preExecutionEnforcement: true, effectiveReadback: true)
        ]
        agent.resourceTelemetry = HostResourceTelemetry(
            sampledAt: now, health: .healthy, cpuPressure: signal(cpuPressure), memoryPressure: signal(0),
            ioPressure: .unavailable, swapTotalBytes: .unavailable, swapUsedBytes: .unavailable,
            zswapStoredBytes: .unavailable, zswapPoolBytes: .unavailable, zramUsedBytes: .unavailable,
            majorFaultsTotal: .unavailable, reclaimScannedPagesTotal: .unavailable,
            reclaimReclaimedPagesTotal: .unavailable, oomKillsTotal: .unavailable, mglruEnabled: .unavailable)
        agent.resourceTelemetryReceivedAt = now
        try await agent.save(on: f.app.db)
    }

    /// Creates a one-CPU VM and waits until it is placed or refused.
    private func createVM(_ f: Fixture, name: String, classID: UUID?) async throws -> VM {
        var body: [String: Any] = [
            "name": name, "imageId": try f.image.requireID().uuidString,
            "projectId": try f.project.requireID().uuidString, "environment": "development", "cpu": 1,
            "memory": Self.gib, "disk": 10 * Self.gib, "networkName": "default",
        ]
        if let classID {
            body["resourceClass"] = [
                "siteID": try f.site.requireID().uuidString, "classID": classID.uuidString,
            ]
        }
        let data = try JSONSerialization.data(withJSONObject: body)
        var id: UUID?
        try await f.app.test(.POST, "/api/vms") { request in
            request.headers.bearerAuthorization = BearerAuthorization(token: f.token)
            request.headers.contentType = .json
            request.body = ByteBuffer(data: data)
        } afterResponse: { response in
            #expect(response.status == .accepted, "\(response.body.string)")
            id = try response.content.decode(AcceptedMutation<VMDetailResponse>.self).resource.id
        }
        let vmID = try #require(id)
        for _ in 0..<200 {
            let vm = try #require(try await VM.find(vmID, on: f.app.db))
            if vm.hypervisorId != nil || vm.failedGeneration != nil { return vm }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw Abort(.requestTimeout, reason: "VM was neither placed nor refused")
    }

    private func resize(
        _ f: Fixture, _ vm: VM, _ body: [String: Any], _ check: (TestingHTTPResponse) throws -> Void
    ) async throws {
        let data = try JSONSerialization.data(withJSONObject: body)
        try await f.app.test(.PUT, "/api/vms/\(try vm.requireID())") { request in
            request.headers.bearerAuthorization = BearerAuthorization(token: f.token)
            request.headers.contentType = .json
            request.body = ByteBuffer(data: data)
        } afterResponse: {
            try check($0)
        }
    }

    @Test("four burstable VMs fit on the one free CPU that holds a single guaranteed VM")
    func fourToOne() async throws {
        try await withFixture { f in
            for index in 0..<4 {
                let vm = try await createVM(
                    f, name: "burst-\(index)", classID: WorkloadResourceClassSnapshot.burstableID)
                #expect(vm.hypervisorId == f.agentID.uuidString, "\(vm.lastError ?? "")")
                #expect(vm.admittedReservation?.cpuMicroUnits == 250_000)
                #expect(vm.admittedReservation?.discountedGuestBytes == vm.admittedReservation?.guestCommitmentBytes)
            }
            let fifth = try await createVM(f, name: "burst-4", classID: WorkloadResourceClassSnapshot.burstableID)
            #expect(fifth.hypervisorId == nil)
            #expect(fifth.lastError?.contains("Resource class=burstable") == true, "\(fifth.lastError ?? "")")
        }
        try await withFixture { f in
            let first = try await createVM(f, name: "plain-0", classID: nil)
            #expect(first.hypervisorId == f.agentID.uuidString && first.resourceClass == nil)
            #expect(try await createVM(f, name: "plain-1", classID: nil).hypervisorId == nil)
        }
    }

    @Test("a host under pressure refuses burstable VMs with the reason and still takes guaranteed ones")
    func pressureGate() async throws {
        try await withFixture { f in
            try await report(f, cpuPressure: 35)
            let refused = try await createVM(f, name: "burst", classID: WorkloadResourceClassSnapshot.burstableID)
            #expect(refused.hypervisorId == nil)
            #expect(
                refused.lastError?.contains("burst-host: CPU pressure is 35.0%, above this class's limit of 10.0%")
                    == true, "\(refused.lastError ?? "")")
            let guaranteed = try await createVM(
                f, name: "steady", classID: WorkloadResourceClassSnapshot.guaranteedID)
            #expect(guaranteed.hypervisorId == f.agentID.uuidString)
        }
    }

    @Test("growth is priced at the site's current ratio, and old grants keep their price")
    func growth() async throws {
        try await withFixture { f in
            let vm = try await createVM(f, name: "grower", classID: WorkloadResourceClassSnapshot.burstableID)
            vm.setStatus(.shutdown)
            try await vm.save(on: f.app.db)
            let site = try #require(try await Site.find(f.site.id, on: f.app.db))
            site.burstableResourceClass = try WorkloadResourceClassSnapshot(
                classID: WorkloadResourceClassSnapshot.burstableID, siteID: try site.requireID(), revision: 2,
                policy: WorkloadResourceClassPolicy(kind: .burstable, cpuAllocationRatio: 2, memoryHighPercent: 80))
            try await site.save(on: f.app.db)
            #expect(try await VM.find(vm.id, on: f.app.db)?.admittedReservation == vm.admittedReservation)

            try await resize(f, vm, ["cpu": 2]) { #expect($0.status == .ok, "\($0.body.string)") }
            let grown = try #require(try await VM.find(vm.id, on: f.app.db))
            // A quarter for the old CPU, half for the new one.
            #expect(grown.cpu == 2 && grown.admittedReservation?.cpuMicroUnits == 750_000)
            #expect(grown.resourceClass?.revision == 2)
            let state = try #require(try await AgentResourceAdmission.find(f.agentID, on: f.app.db)).state
            #expect(state.pending.map(\.cpuMicroUnits) == [500_000])

            // The original quarter and the new half both remain charged.
            #expect(state.amounts.cpuMicroUnits == 750_000)
            try await resize(f, vm, ["cpu": 4]) {
                #expect($0.status == .conflict)
                #expect($0.body.string.contains("0.25 physical CPUs"), "\($0.body.string)")
            }
            #expect(try await VM.find(vm.id, on: f.app.db)?.cpu == 2)
        }
    }

    @Test("pressure refuses growth but never a shrink or an unrelated edit")
    func growthUnderPressure() async throws {
        try await withFixture { f in
            let vm = try await createVM(f, name: "resident", classID: WorkloadResourceClassSnapshot.burstableID)
            vm.setStatus(.shutdown)
            try await vm.save(on: f.app.db)
            try await report(f, cpuPressure: 35)
            try await resize(f, vm, ["cpu": 2]) {
                #expect($0.status == .unprocessableEntity)
                #expect($0.body.string.contains("CPU pressure is 35.0%"), "\($0.body.string)")
            }
            try await resize(f, vm, ["memory": Self.gib / 2]) { #expect($0.status == .ok, "\($0.body.string)") }
            let shrunk = try #require(try await VM.find(vm.id, on: f.app.db))
            #expect(shrunk.memory == Self.gib / 2 && shrunk.cpu == 1)
            #expect(shrunk.admittedReservation == vm.admittedReservation)
        }
    }
}
