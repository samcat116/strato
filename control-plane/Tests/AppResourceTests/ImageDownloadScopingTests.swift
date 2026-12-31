import Fluent
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Tests for scoping agent image downloads to the images an agent was actually
/// handed (issue #562). The control plane records a coordination grant at every
/// point it emits download URLs — desired-state sync assembly for a VM placed
/// on the agent, and the volume create it asks an agent to service — and the
/// download route serves an agent only what it holds a grant for.
///
/// The route-level half of this lives in `ImageDownloadMTLSTests`, which has
/// the running-server harness the XFCC provenance check needs; these cover the
/// grant-recording side, where a missed path would mean a silently broken image
/// pull in production.
@Suite("Image download scoping", .serialized, .postgresFixture)
final class ImageDownloadScopingTests {

    private func withScopingApp(
        _ test: (Application, TestDataBuilder, Project, User) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "scoping-user", email: "scoping@example.com")
            let org = try await builder.createOrganization(name: "Scoping Org")
            let project = try await builder.createProject(
                name: "Scoping Project", description: "image download scoping", organization: org)

            try await test(app, builder, project, user)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("Forty VM images and image-sourced volumes receive one grant batch per sync")
    func manyWorkloadsShareOneGrantBatch() async throws {
        try await withScopingApp { app, builder, project, user in
            let agentID = try await self.registerAgent(app: app, named: "batch-agent")
            let image = try await builder.createImage(project: project, uploadedBy: user)
            let store = CoordinationFixtureStore()
            app.coordination = CoordinationService(store: store, logger: app.logger)
            for index in 0..<40 {
                let vm = try await builder.createVM(name: "batch-vm-\(index)", project: project)
                vm.hypervisorId = agentID
                vm.$sourceImage.id = image.id
                try await vm.save(on: app.db)
                let boot = try await attachBootVolume(to: vm, on: agentID, using: app.db)
                boot.$sourceImage.id = image.id
                try await boot.save(on: app.db)
            }
            let sync = try await app.desiredStateAssembler.assemble(agentId: agentID)
            #expect(sync.vms.values.count == 40)
            #expect(sync.volumes.values.count == 40)
            let batches = await store.batches
            #expect(batches.count == 1)
            #expect(batches.first == [CoordinationService.imageDownloadGrantKey(agentId: agentID, imageId: image.id!)])
        }
    }

    @Test("Placement reservation can lock and update the VM on another connection")
    func reservationRunsOutsideVMLock() async throws {
        try await withScopingApp { app, builder, project, user in
            let agentID = try await self.registerAgent(app: app, named: "reservation-agent")
            let vm = try await builder.createVM(name: "reservation-vm", project: project)
            let vmID = try vm.requireID()
            try await attachBootVolume(to: vm, on: nil, using: app.db)
            let store = CoordinationFixtureStore {
                // NOWAIT proves placement does not hold this row lock while
                // contacting the store. Update an unplaced metadata switch too:
                // that field deliberately changes without a generation bump.
                try await app.db.transaction { tx in
                    let sql = try #require(tx as? any SQLDatabase)
                    try await sql.raw("SELECT id FROM vms WHERE id = \(bind: vmID) FOR UPDATE NOWAIT").run()
                    let current = try #require(try await VM.find(vmID, on: tx))
                    current.metadataEnabled = false
                    try await current.save(on: tx)
                }
            }
            app.coordination = CoordinationService(store: store, logger: app.logger)
            // Restore presence into the instrumented store after swapping it.
            let agent = try #require(try await Agent.find(UUID(uuidString: agentID), on: app.db))
            await app.coordination.recordAgentPresence(agentKey: agent.identity.key)
            try await app.workloadPlacement.createVM(vm: vm, db: app.db)
            let placed = try #require(try await VM.find(vmID, on: app.db))
            #expect(placed.hypervisorId == agentID)
            #expect(placed.metadataEnabled == false)
        }
    }

    private func registerAgent(
        app: Application, named name: String, protocolMajor: Int = Int(AgentProtocolCompatibility.major)
    ) async throws -> String {
        try await TestDataBuilder(db: app.db).registerAgent(
            on: app, named: name, hostname: "\(name).test", protocolMajor: protocolMajor)
    }

    private func hasGrant(app: Application, agentId: String, image: Image) async -> Bool {
        await app.coordination.hasImageDownloadGrant(agentId: agentId, imageId: image.id!) ?? false
    }

    /// The long-poll design leans on the repetition (STR-146). A conditional
    /// poll assembles at least once even when it ends in `304`, so grants get
    /// recorded for payloads that are never delivered — routinely, not just in
    /// a race. The grant has to outlive such a payload, because the agent may
    /// still be fetching from the URLs of the previous one. That is safe only
    /// because a grant is *additive* and scoped to the placement the assembly
    /// just read: re-recording cannot widen access beyond what that placement
    /// already authorizes.
    ///
    /// The rejected "cache assembled payloads" alternative is different in
    /// kind: it would grant against a *stale* placement. If grants ever become
    /// scoped-and-narrowing rather than additive, this test is where that
    /// shows up.
    @Test("Sync assembly, however often repeated, grants a VM's image to its agent and nothing else")
    func syncAssemblyGrantsPlacedImage() async throws {
        try await withScopingApp { app, builder, project, user in
            let image = try await builder.createImage(
                project: project, uploadedBy: user, storagePath: "scoping/disk.qcow2")
            let unused = try await builder.createImage(
                name: "Unused Image", project: project, uploadedBy: user, storagePath: "scoping/unused.qcow2")
            let placedAgent = try await self.registerAgent(app: app, named: "placed-agent")
            let otherAgent = try await self.registerAgent(app: app, named: "other-agent")

            let vm = try await builder.createVM(name: "scoped-vm", project: project)
            vm.hypervisorId = placedAgent
            vm.$sourceImage.id = image.id
            try await vm.save(on: app.db)
            try await attachBootVolume(to: vm, on: placedAgent, using: app.db)

            for assembly in 1...3 {
                let message = try await app.desiredStateAssembler.assemble(agentId: placedAgent)
                #expect(message.vms.values.first?.imageInfo.imageID == image.id?.uuidString)
                #expect(
                    await self.hasGrant(app: app, agentId: placedAgent, image: image), "assembly \(assembly)")
            }
            #expect(await self.hasGrant(app: app, agentId: placedAgent, image: unused) == false)

            // The agent the VM is not placed on assembles an empty sync, and
            // gets nothing — this is the isolation the issue asks for.
            let empty = try await app.desiredStateAssembler.assemble(agentId: otherAgent)
            #expect(empty.vms.values.isEmpty)
            #expect(await self.hasGrant(app: app, agentId: otherAgent, image: image) == false)
        }
    }

    @Test("Sync assembly grants nothing for a VM whose image is not ready")
    func notReadyImageIsNotGranted() async throws {
        try await withScopingApp { app, builder, project, user in
            // A pending image emits no download URLs, so it must leave no
            // grant behind either.
            let image = try await builder.createImage(
                project: project, status: .pending, uploadedBy: user)
            let agentId = try await self.registerAgent(app: app, named: "pending-image-agent")

            let vm = try await builder.createVM(name: "pending-image-vm", project: project)
            vm.hypervisorId = agentId
            vm.$sourceImage.id = image.id
            try await vm.save(on: app.db)
            try await attachBootVolume(to: vm, on: agentId, using: app.db)

            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)
            #expect(message.vms.values.first?.hasImageInfo == false)
            #expect(await self.hasGrant(app: app, agentId: agentId, image: image) == false)
        }
    }

    /// The volume-from-image grant moved from RPC dispatch to sync assembly
    /// with STR-148, because there is no dispatch left: a volume's image is
    /// fetched by the agent converging its desired entry, and assembly is the
    /// only place that knows which agent that is. Same invariant as the VM
    /// case above — emitting the URLs is what authorizes the fetch.
    @Test("Assembling a volume's desired state grants the source image to its agent and no other")
    func volumeAssemblyGrantsPlacedAgent() async throws {
        try await withScopingApp { app, builder, project, user in
            let image = try await builder.createImage(
                project: project, uploadedBy: user, storagePath: "scoping/volume-source.qcow2")
            let owner = try await self.registerAgent(app: app, named: "volume-owner")
            let other = try await self.registerAgent(app: app, named: "volume-bystander")

            // A detached volume: `volumes_canonical_boot` reserves the boot
            // type for a volume attached as the canonical disk0, and the
            // grant under test rides the image source, not the volume type.
            let volume = Volume(
                name: "scoped-volume",
                description: "volume from image",
                projectID: project.id!, environment: "development",
                size: 10 * 1024 * 1024 * 1024,
                format: .qcow2,
                createdByID: user.id!,
                sourceImageID: image.id
            )
            try await volume.save(on: app.db)
            try await placeVolume(volume, on: owner, using: app.db)

            let bystander = try await app.desiredStateAssembler.assemble(agentId: other)
            #expect(bystander.volumes.values.isEmpty)
            let message = try await app.desiredStateAssembler.assemble(agentId: owner)
            #expect(message.volumes.values.first?.source.kind == DesiredVolumeSource.image)

            #expect(await self.hasGrant(app: app, agentId: owner, image: image))
            #expect(await self.hasGrant(app: app, agentId: other, image: image) == false)
        }
    }
}
