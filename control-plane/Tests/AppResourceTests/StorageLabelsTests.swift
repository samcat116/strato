import AppTestSupport
import Fluent
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// Labels and annotations on sandboxes, images, volumes and every kind of
/// snapshot (STR-466), and what a copy of one starts with.
@Suite("Storage Labels", .serialized, .postgresFixture)
struct StorageLabelsTests {

    enum Kind: String, CaseIterable {
        case image, volume, sandbox, volumeSnapshot, sandboxSnapshot, vmSnapshot
    }

    /// The ways to copy something that has labels.
    enum Copy: String, CaseIterable {
        case volumeSnapshot, volumeClone, volumeFromSnapshot
        case sandboxSnapshot, sandboxFork, sandboxForkBatch
        case vmSnapshot
    }

    private struct Metadata: Content, Equatable {
        var labels: [String: String]
        var annotations: [String: String]
    }

    private struct Body: Content {
        var name: String?
        var labels: [String: String]?
        var annotations: [String: String]?
        var projectId: UUID?
        var sizeGB: Int?
        var image: String?
        var sourceURL: String?
        var sourceSnapshotId: UUID?
        var restoreFrom: UUID?
        var count: Int?
    }

    private struct Fixture {
        let app: Application
        let project: Project
        let image: Image
        let volume: Volume
        let sandbox: Sandbox
        let vm: VM
        let volumeSnapshot: VolumeSnapshot
        let sandboxSnapshot: SandboxSnapshot
        let vmSnapshot: VMSnapshot
        let admin: String
        /// May update and copy all of them, but not change their labels.
        let editor: String

        func path(_ kind: Kind) throws -> String {
            let project = "/api/projects/\(try project.requireID())"
            let volume = "/api/volumes/\(try volume.requireID())"
            let sandbox = "/api/sandboxes/\(try sandbox.requireID())"
            return switch kind {
            case .image: "\(project)/images/\(try image.requireID())"
            case .volume: volume
            case .sandbox: sandbox
            case .volumeSnapshot: "\(volume)/snapshots/\(try volumeSnapshot.requireID())"
            case .sandboxSnapshot: "\(sandbox)/snapshots/\(try sandboxSnapshot.requireID())"
            case .vmSnapshot: "/api/vms/\(try vm.requireID())/snapshots/\(try vmSnapshot.requireID())"
            }
        }

        func stored(_ kind: Kind) async throws -> Metadata {
            let row: (any LabeledResource)? =
                switch kind {
                case .image: try await Image.find(image.id, on: app.db)
                case .volume: try await Volume.find(volume.id, on: app.db)
                case .sandbox: try await Sandbox.find(sandbox.id, on: app.db)
                case .volumeSnapshot: try await VolumeSnapshot.find(volumeSnapshot.id, on: app.db)
                case .sandboxSnapshot: try await SandboxSnapshot.find(sandboxSnapshot.id, on: app.db)
                case .vmSnapshot: try await VMSnapshot.find(vmSnapshot.id, on: app.db)
                }
            return try metadata(row)
        }

        func metadata(_ row: (any LabeledResource)?) throws -> Metadata {
            let row = try #require(row)
            return Metadata(labels: row.labels, annotations: row.annotations)
        }

        @discardableResult
        func send(
            _ method: HTTPMethod, _ path: String, as token: String, _ body: Body? = nil
        ) async throws -> TestingHTTPResponse {
            var result: TestingHTTPResponse?
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                if let body { try req.content.encode(body) }
            } afterResponse: { response in
                result = response
            }
            return try #require(result)
        }

        func upload(_ fields: [String: String], as token: String) async throws -> TestingHTTPResponse {
            let boundary = "labels-boundary"
            var body = ""
            for (name, value) in fields {
                body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
            }
            body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"disk.raw\"\r\n"
            body += "Content-Type: application/octet-stream\r\n\r\n\(String(repeating: "x", count: 1024))\r\n"
            body += "--\(boundary)--\r\n"
            var result: TestingHTTPResponse?
            try await app.test(.POST, "/api/projects/\(try project.requireID())/images") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.contentType = HTTPMediaType(
                    type: "multipart", subType: "form-data", parameters: ["boundary": boundary])
                req.body = ByteBuffer(string: body)
            } afterResponse: { response in
                result = response
            }
            return try #require(result)
        }

        /// Makes one copy and returns what each new row starts with. Every
        /// source has the labels and annotations of `sourceMetadata`.
        func copy(
            _ copy: Copy, as token: String, _ metadata: Body = Body()
        ) async throws -> (status: HTTPStatus, copies: [Metadata]) {
            var body = metadata
            body.name = "copy"
            let volumePath = try path(.volume)
            let path: String
            switch copy {
            case .volumeSnapshot: path = "\(volumePath)/snapshot"
            case .volumeClone: path = "\(volumePath)/clone"
            case .volumeFromSnapshot:
                path = "/api/volumes"
                if body.projectId == nil { body.projectId = try project.requireID() }
                body.sizeGB = 10
                body.sourceSnapshotId = try volumeSnapshot.requireID()
            case .sandboxSnapshot: path = "\(try self.path(.sandbox))/snapshots"
            case .sandboxFork:
                path = "/api/sandboxes"
                if body.projectId == nil { body.projectId = try project.requireID() }
                body.restoreFrom = try sandboxSnapshot.requireID()
            case .sandboxForkBatch:
                path = "\(try self.path(.sandboxSnapshot))/fork"
                body.count = 2
            case .vmSnapshot: path = "/api/vms/\(try vm.requireID())/snapshots"
            }
            let response = try await send(.POST, path, as: token, body)
            let rows: [any LabeledResource] =
                switch copy {
                case .volumeSnapshot:
                    try await VolumeSnapshot.query(on: app.db).filter(\.$name == "copy").all()
                case .volumeClone, .volumeFromSnapshot:
                    try await Volume.query(on: app.db).filter(\.$name == "copy").all()
                case .sandboxSnapshot:
                    try await SandboxSnapshot.query(on: app.db).filter(\.$name == "copy").all()
                case .sandboxFork, .sandboxForkBatch:
                    try await Sandbox.query(on: app.db).filter(\.$id != sandbox.requireID()).all()
                case .vmSnapshot:
                    try await VMSnapshot.query(on: app.db).filter(\.$name == "copy").all()
                }
            return (response.status, try rows.map { try self.metadata($0) })
        }
    }

    private static let sourceMetadata = Metadata(labels: ["data": "restricted"], annotations: ["owner": "Kim"])

    /// One resource of each kind, on a host that can snapshot all of them.
    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let storeRoot = NSTemporaryDirectory() + "storage-labels-\(UUID().uuidString)"
            app.imageObjectStore = FilesystemImageObjectStore(rootPath: storeRoot)
            defer { try? FileManager.default.removeItem(atPath: storeRoot) }

            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Storage Labels Org")
            let project = try await builder.createProject(
                name: "Storage", description: "d", organization: organization)
            var tokens: [String] = []
            var users: [User] = []
            for role in ["admin", "editor"] {
                let user = try await builder.createUser(username: "labels-\(role)", email: "labels-\(role)@example.com")
                try await builder.addUserToOrganization(user: user, organization: organization, role: role)
                user.currentOrganizationId = try organization.requireID()
                try await user.save(on: app.db)
                users.append(user)
                tokens.append(try await user.generateAPIKey(on: app.db))
            }
            let owner = users[0]
            let ownerID = try owner.requireID()
            let projectID = try project.requireID()

            let agentID = try await builder.registerAgent(
                on: app, named: "labels-agent", architecture: .current,
                hypervisors: [
                    HypervisorSupport(type: .qemu, available: true, accelerated: true, supportsSnapshots: true),
                    HypervisorSupport(
                        type: .firecracker, available: true, accelerated: true, supportsSnapshots: true,
                        version: FirecrackerSnapshotFeatures.networkOverridesMinimumVersion),
                ],
                protocolCapabilities: [AgentProtocolCompatibility.volumeSnapshotExport], sandboxCapable: true)

            func label(_ row: some LabeledResource) {
                row.labels = Self.sourceMetadata.labels
                row.annotations = Self.sourceMetadata.annotations
            }

            let vm = try await builder.createVM(name: "vm", project: project)
            label(vm)
            vm.hypervisorId = agentID
            vm.setStatus(.running)
            vm.desiredStatus = .running
            vm.generation = 1
            vm.observedGeneration = 1
            try await vm.save(on: app.db)
            try await attachBootVolume(to: vm, on: agentID, using: app.db)
            let vmSnapshot = VMSnapshot(
                name: "source", vmID: try vm.requireID(), projectID: projectID, environment: vm.environment,
                agentId: agentID, createdByID: ownerID)
            vmSnapshot.status = .ready
            label(vmSnapshot)
            try await vmSnapshot.save(on: app.db)

            let sandbox = try await builder.createSandbox(name: "sandbox", project: project)
            label(sandbox)
            sandbox.hypervisorId = agentID
            sandbox.setStatus(.running)
            sandbox.desiredStatus = .running
            sandbox.generation = 1
            sandbox.observedGeneration = 1
            try await sandbox.save(on: app.db)
            let sandboxSnapshot = SandboxSnapshot(
                name: "source", sandboxID: try sandbox.requireID(), projectID: projectID,
                environment: sandbox.environment, agentId: agentID, createdByID: ownerID)
            sandboxSnapshot.status = .ready
            sandboxSnapshot.architecture = CPUArchitecture.current.protocolValue
            sandboxSnapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
            sandboxSnapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
            label(sandboxSnapshot)
            try await sandboxSnapshot.save(on: app.db)

            let volume = try await builder.createVolume(
                name: "volume", project: project, generation: 1, observedGeneration: 1,
                poolID: StoragePool.defaultPool(on: app.db).requireID(), createdBy: owner)
            label(volume)
            try await volume.save(on: app.db)
            try await placeVolume(volume, on: agentID, using: app.db)
            let volumeSnapshot = VolumeSnapshot(
                name: "source", description: "", volumeID: try volume.requireID(), projectID: projectID,
                environment: volume.environment, size: 1 << 30, agentId: agentID, createdByID: ownerID)
            volumeSnapshot.status = .available
            volumeSnapshot.observedGeneration = 1
            label(volumeSnapshot)
            try await volumeSnapshot.save(on: app.db)

            let image = try await builder.createImage(project: project, uploadedBy: owner)
            label(image)
            try await image.save(on: app.db)

            let fixture = Fixture(
                app: app, project: project, image: image, volume: volume, sandbox: sandbox, vm: vm,
                volumeSnapshot: volumeSnapshot, sandboxSnapshot: sandboxSnapshot, vmSnapshot: vmSnapshot,
                admin: tokens[0], editor: tokens[1])
            try await withLabelHistoryChecked(app) { try await test(fixture) }
        }
    }

    // MARK: - Updating

    @Test("An admin sets, keeps and clears labels and annotations on every kind")
    func setKeepAndClear() async throws {
        try await withFixture { fixture in
            for kind in Kind.allCases {
                let path = try fixture.path(kind)
                let expected = Metadata(labels: ["team": "web"], annotations: ["note": "new"])
                let set = try await fixture.send(
                    .PUT, path, as: fixture.admin, Body(labels: expected.labels, annotations: expected.annotations))
                #expect(set.status == .ok, "\(kind)")
                #expect(try set.content.decode(Metadata.self) == expected, "\(kind)")

                // Leaving a field out keeps it.
                try await fixture.send(.PUT, path, as: fixture.admin, Body(annotations: ["note": "newer"]))
                #expect(
                    try await fixture.stored(kind) == Metadata(labels: ["team": "web"], annotations: ["note": "newer"]),
                    "\(kind)")
                try await fixture.send(.PUT, path, as: fixture.admin, Body(labels: [:]))
                #expect(
                    try await fixture.stored(kind) == Metadata(labels: [:], annotations: ["note": "newer"]), "\(kind)")

                let invalid = try await fixture.send(.PUT, path, as: fixture.admin, Body(labels: ["": "x"]))
                #expect(invalid.status == .badRequest, "\(kind)")
            }
        }
    }

    @Test("An editor changes annotations but not labels, and a refused request saves nothing")
    func editorCannotChangeLabels() async throws {
        try await withFixture { fixture in
            for kind in Kind.allCases {
                let path = try fixture.path(kind)
                for labels in [["data": "public"], ["data": "restricted", "more": "x"], [:]] {
                    let refused = try await fixture.send(
                        .PUT, path, as: fixture.editor, Body(labels: labels, annotations: ["note": "refused"]))
                    #expect(refused.status == .forbidden, "\(kind)")
                    #expect(refused.body.string.contains("label:manage"), "\(kind)")
                }
                #expect(try await fixture.stored(kind) == Self.sourceMetadata, "\(kind)")

                // Sending back the labels that are already there changes nothing.
                let accepted = try await fixture.send(
                    .PUT, path, as: fixture.editor,
                    Body(labels: Self.sourceMetadata.labels, annotations: ["note": "mine"]))
                #expect(accepted.status == .ok, "\(kind)")
                #expect(
                    try await fixture.stored(kind)
                        == Metadata(labels: Self.sourceMetadata.labels, annotations: ["note": "mine"]), "\(kind)")
            }
        }
    }

    @Test("The labels of a snapshot that is being deleted cannot change")
    func deletedSnapshotIsRefused() async throws {
        try await withFixture { fixture in
            fixture.volumeSnapshot.desiredStatus = .absent
            fixture.sandboxSnapshot.desiredStatus = .absent
            fixture.vmSnapshot.desiredStatus = .absent
            try await fixture.volumeSnapshot.save(on: fixture.app.db)
            try await fixture.sandboxSnapshot.save(on: fixture.app.db)
            try await fixture.vmSnapshot.save(on: fixture.app.db)
            for kind in [Kind.volumeSnapshot, .sandboxSnapshot, .vmSnapshot] {
                let refused = try await fixture.send(
                    .PUT, fixture.path(kind), as: fixture.admin, Body(labels: ["team": "web"]))
                #expect(refused.status == .conflict, "\(kind)")
                #expect(try await fixture.stored(kind) == Self.sourceMetadata, "\(kind)")
            }
        }
    }

    // MARK: - Finding

    @Test("Every list finds resources by their labels and annotations", arguments: Kind.allCases)
    func listsAreFiltered(kind: Kind) async throws {
        try await withFixture { fixture in
            let item = try fixture.path(kind)
            try await fixture.send(
                .PUT, item, as: fixture.admin,
                Body(labels: metadataFilterLabels, annotations: metadataFilterAnnotations))
            let id = try #require(item.split(separator: "/").last.flatMap { UUID(uuidString: String($0)) })
            var lists = [item.split(separator: "/").dropLast().map { "/\($0)" }.joined()]
            if kind == .volumeSnapshot {
                lists.append("/api/volume-snapshots?project_id=\(try fixture.project.requireID())")
            }
            for list in lists {
                try await expectMetadataFilters(fixture.app, list: list, find: id, as: fixture.admin)
            }
        }
    }

    // MARK: - Creating

    @Test("Setting labels on something new takes the label permission", arguments: [Kind.image, .volume, .sandbox])
    func createWithLabels(kind: Kind) async throws {
        try await withFixture { fixture in
            var body = Body(name: "created", labels: ["team": "web"], annotations: ["note": "new"])
            body.projectId = try fixture.project.requireID()
            let path: String
            switch kind {
            case .volume:
                path = "/api/volumes"
                body.sizeGB = 1
            case .sandbox:
                path = "/api/sandboxes"
                body.image = "ghcr.io/acme/worker:v1"
            default:
                path = "/api/projects/\(try fixture.project.requireID())/images"
            }
            func created() async throws -> (any LabeledResource)? {
                switch kind {
                case .volume: try await Volume.query(on: fixture.app.db).filter(\.$name == "created").first()
                case .sandbox: try await Sandbox.query(on: fixture.app.db).filter(\.$name == "created").first()
                default: try await Image.query(on: fixture.app.db).filter(\.$name == "created").first()
                }
            }

            let refused = try await fixture.send(.POST, path, as: fixture.editor, body)
            #expect(refused.status == .forbidden)
            #expect(refused.body.string.contains("label:manage"))
            #expect(try await created() == nil)

            let accepted = try await fixture.send(.POST, path, as: fixture.admin, body)
            #expect([.ok, .accepted].contains(accepted.status), "\(accepted.body.string)")
            #expect(
                try await fixture.metadata(created())
                    == Metadata(labels: ["team": "web"], annotations: ["note": "new"]))
        }
    }

    @Test("An uploaded image takes labels as JSON form fields")
    func uploadWithLabels() async throws {
        try await withFixture { fixture in
            func uploaded(_ name: String) async throws -> Image? {
                try await Image.query(on: fixture.app.db).filter(\.$name == name).first()
            }
            let fields = ["name": "uploaded", "labels": #"{"team":"web"}"#, "annotations": #"{"note":"new"}"#]
            let refused = try await fixture.upload(fields, as: fixture.editor)
            #expect(refused.status == .forbidden)
            #expect(try await uploaded("uploaded") == nil)

            var malformed = fields
            malformed["labels"] = "team=web"
            #expect(try await fixture.upload(malformed, as: fixture.admin).status == .badRequest)
            #expect(try await uploaded("uploaded") == nil)

            let accepted = try await fixture.upload(fields, as: fixture.admin)
            #expect(accepted.status == .ok, "\(accepted.body.string)")
            #expect(
                try await fixture.metadata(uploaded("uploaded"))
                    == Metadata(labels: ["team": "web"], annotations: ["note": "new"]))
        }
    }

    // MARK: - Copying

    @Test("A copy made without the label permission keeps the labels of its source", arguments: Copy.allCases)
    func copyKeepsLabels(copy: Copy) async throws {
        try await withFixture { fixture in
            if copy == .volumeFromSnapshot { try await export(fixture) }
            for labels in [["data": "public"], [:]] {
                let refused = try await fixture.copy(copy, as: fixture.editor, Body(labels: labels))
                #expect(refused.status == .forbidden)
                #expect(refused.copies.isEmpty)
            }

            let kept = try await fixture.copy(copy, as: fixture.editor)
            #expect(kept.status == .accepted)
            #expect(
                kept.copies == Array(repeating: Self.sourceMetadata, count: copy == .sandboxForkBatch ? 2 : 1))
        }
    }

    @Test("Someone who may change labels can replace them on a copy", arguments: Copy.allCases)
    func adminReplacesLabels(copy: Copy) async throws {
        try await withFixture { fixture in
            if copy == .volumeFromSnapshot { try await export(fixture) }
            let expected = Metadata(labels: ["data": "public"], annotations: [:])
            let made = try await fixture.copy(
                copy, as: fixture.admin, Body(labels: expected.labels, annotations: expected.annotations))
            #expect(made.status == .accepted)
            #expect(!made.copies.isEmpty)
            #expect(made.copies.allSatisfy { $0 == expected })
        }
    }

    @Test("A project admin can't change a locked label by copying", arguments: Copy.allCases)
    func copyKeepsLockedLabel(copy: Copy) async throws {
        try await withFixture { fixture in
            if copy == .volumeFromSnapshot { try await export(fixture) }
            let projectAdmin = try await admin(of: [fixture.project], fixture)
            _ = try await LabelKeyLocks.lock(
                ["data"], at: IAMNode(type: .organization, id: #require(fixture.project.$organization.id)),
                createdBy: nil, on: fixture.app.db)

            for labels in [["data": "public"], [:]] {
                let refused = try await fixture.copy(copy, as: projectAdmin, Body(labels: labels))
                #expect(refused.status == .forbidden)
                #expect(refused.copies.isEmpty)
            }
            // The locked label goes along, and others can be added.
            let labels = ["data": "restricted", "team": "web"]
            let made = try await fixture.copy(copy, as: projectAdmin, Body(labels: labels))
            #expect(made.status == .accepted)
            #expect(!made.copies.isEmpty)
            #expect(made.copies.allSatisfy { $0.labels == labels })
        }
    }

    @Test(
        "Bringing a label into another project takes the permission where its key is locked there",
        arguments: [Copy.sandboxFork, .sandboxForkBatch])
    func copyIntoALock(copy: Copy) async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            let organizationID = try #require(fixture.project.$organization.id)
            let builder = TestDataBuilder(db: db)
            let folder = try await builder.createOU(
                name: "Locked", description: "d",
                organization: #require(await Organization.find(organizationID, on: db)))
            let destination = try await builder.createProject(name: "Destination", description: "d", ou: folder)
            let caller = try await admin(of: [fixture.project, destination], fixture)
            _ = try await LabelKeyLocks.lock(
                ["data"], at: IAMNode(type: .organizationalUnit, id: folder.requireID()), createdBy: nil, on: db)

            let body = Body(projectId: try destination.requireID())
            // Neither with it nor by dropping it, which would hide what it says there.
            for labels in [nil, ["team": "web"]] {
                var body = body
                body.labels = labels
                let refused = try await fixture.copy(copy, as: caller, body)
                #expect(refused.status == .forbidden)
                #expect(refused.copies.isEmpty)
            }
            let made = try await fixture.copy(copy, as: fixture.admin, body)
            #expect(made.status == .accepted)
            #expect(!made.copies.isEmpty && made.copies.allSatisfy { $0 == Self.sourceMetadata })
        }
    }

    /// The key of somebody who administers `projects`, and nothing above them.
    private func admin(of projects: [Project], _ fixture: Fixture) async throws -> String {
        let db = fixture.app.db
        let builder = TestDataBuilder(db: db)
        let organizationID = try #require(fixture.project.$organization.id)
        let organization = try #require(await Organization.find(organizationID, on: db))
        let user = try await builder.createUser(username: "labels-project", email: "labels-project@example.com")
        try await builder.addUserToOrganization(user: user, organization: organization)
        user.currentOrganizationId = organizationID
        try await user.save(on: db)
        for project in projects {
            try await RoleBindingService.grant(
                principalType: .user, principalID: user.requireID(), role: .admin, nodeType: .project,
                nodeID: project.requireID(), createdBy: nil, on: db)
        }
        return try await user.generateAPIKey(on: db)
    }

    /// A volume is made only from a snapshot whose data is in object storage.
    private func export(_ fixture: Fixture) async throws {
        let sql = try #require(fixture.app.db as? any SQLDatabase)
        try await sql.raw(
            """
            INSERT INTO volume_snapshot_exports
                (id, snapshot_id, project_id, environment, chain_length, volume_size, attempt_id, stored_bytes,
                 completed_at)
            VALUES (gen_random_uuid(), \(bind: fixture.volumeSnapshot.requireID()),
                    \(bind: fixture.project.requireID()), 'development', 1, 1, gen_random_uuid(), 1, now())
            """
        ).run()
        fixture.volumeSnapshot.exportedAt = Date()
        try await fixture.volumeSnapshot.save(on: fixture.app.db)
    }
}
