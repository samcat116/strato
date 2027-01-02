import Testing
import Vapor
import Fluent
import VaporTesting
import AppTestSupport
@testable import App

/// Regression tests for the Codex finding on PR #293: `createVolume` accepted
/// `sourceImageId` after checking only that the image exists and is ready, never
/// asking the authorization layer whether the caller can read it. A user could therefore create a
/// volume from another project's image and have `provisionVolume` sign a download
/// URL for it. These tests pin the fix: image read is withheld while project
/// `create_volume` is still granted, and the request must fail with 403.
@Suite("Volume Authorization Tests", .serialized, .postgresFixture)
final class VolumeAuthorizationTests {

    /// Boots a configured test app with a non-admin user, org, project, and a
    /// ready image in that project.
    private func withVolumeTestApp(
        _ test: (Application, Project, Image, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "volauthuser",
                email: "volauth@example.com",
                displayName: "Volume Auth User",
                isSystemAdmin: false
            )
            let org = try await builder.createOrganization(name: "Volume Auth Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)

            let project = try await builder.createProject(
                name: "Volume Auth Project",
                description: "Project for volume authorization tests",
                organization: org
            )
            let image = try await builder.createImage(
                name: "volume-source-image",
                project: project,
                status: .ready,
                uploadedBy: user
            )
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, project, image, token)

        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    private func createVolumeBody(project: Project, image: Image) -> CreateVolumeRequest {
        CreateVolumeRequest(
            name: "vol-from-image",
            description: "volume sourced from an image",
            projectId: project.id!, environment: nil,
            sizeGB: 10,
            format: "qcow2",
            volumeType: "data",
            sourceImageId: image.id!,
            iopsTotal: nil,
            bpsTotal: nil
        )
    }

    @Test("POST /api/volumes with a sourceImageId the user cannot read is denied (403)")
    func createFromImageDeniedWithoutImagePermission() async throws {
        try await withVolumeTestApp { app, project, _, token in
            // The caller may create volumes in their own project, but the
            // source image lives in a foreign organization no binding
            // reaches — the exact cross-project leak this test pins.
            let builder = TestDataBuilder(db: app.db)
            let foreignOrg = try await builder.createOrganization(name: "Foreign Image Org")
            let foreignProject = try await builder.createProject(
                name: "Foreign Image Project", description: "elsewhere", organization: foreignOrg)
            let foreignUploader = try await builder.createUser(
                username: "foreign-uploader", email: "foreign-uploader@example.com")
            let foreignImage = try await builder.createImage(
                name: "Foreign Image", project: foreignProject, uploadedBy: foreignUploader)

            try await app.test(.POST, "/api/volumes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(self.createVolumeBody(project: project, image: foreignImage))
            } afterResponse: { res in
                // Before the fix this returned 200 and kicked off provisioning,
                // which signs a download URL for an image the caller can't read.
                #expect(res.status == .forbidden)
                #expect(res.body.string.contains("Access denied to image"))
            }

            // The unauthorized request must not have left a volume behind.
            let volumeCount = try await Volume.query(on: app.db).count()
            #expect(volumeCount == 0)
        }
    }

    /// Volume create returns `202 Accepted` since STR-148: the mutation is
    /// accepted and converged, not performed in-band.
    @Test("POST /api/volumes with a readable sourceImageId is accepted (202)")
    func createFromImageAllowedWithPermission() async throws {
        try await withVolumeTestApp { app, project, image, token in
            try await app.test(.POST, "/api/volumes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(self.createVolumeBody(project: project, image: image))
            } afterResponse: { res in
                #expect(res.status == .accepted)
                let accepted = try res.content.decode(AcceptedMutation<VolumeResponse>.self)
                #expect(accepted.resource.sourceImageId == image.id)
                #expect(accepted.targetGeneration == 1)
            }

            // Placement runs on a detached task that touches app.db; wait for it
            // to settle (no agents connected → degraded) so it can't race
            // application shutdown during test teardown.
            var placed: Volume?
            for _ in 0..<100 {
                placed = try await Volume.query(on: app.db).first()
                if placed?.conditions.degraded != nil { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(placed?.conditions.degraded != nil)
        }
    }

    @Test("A block for production covers the volumes and snapshots there, and no others")
    func environmentBlock() async throws {
        try await withProjectApp(prefix: "volume-env") { app, builder, fixture in
            let projectID = try fixture.project.requireID()
            try await saveBlock(
                ["volume:delete", "volume:snapshot"], at: IAMNode(type: .project, id: projectID),
                when: #"resource has environment && resource.environment == "production""#, on: app.db)
            let version = try await PolicySetVersionService.current(on: app.db)
            await app.cedarPolicySet.rebuild(version: version, on: app.db)

            for (environment, blocked) in [("production", true), ("development", false)] {
                let volume = try await builder.createVolume(
                    name: "\(environment)-data", project: fixture.project, environment: environment,
                    createdBy: fixture.user)
                let volumeID = try volume.requireID()
                let snapshot = VolumeSnapshot(
                    name: "one", description: "", volumeID: volumeID, projectID: projectID,
                    environment: environment, size: volume.size, createdByID: nil)
                try await snapshot.save(on: app.db)
                let snapshotID = try snapshot.requireID()

                func status(_ method: HTTPMethod, _ path: String) async throws -> HTTPStatus {
                    var status = HTTPStatus.internalServerError
                    try await app.test(method, path) { req in
                        req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                    } afterResponse: {
                        status = $0.status
                    }
                    return status
                }

                #expect(try await status(.GET, "/api/volumes/\(volumeID)") == .ok)
                let expected: HTTPStatus = blocked ? .forbidden : .accepted
                #expect(
                    try await status(.DELETE, "/api/volumes/\(volumeID)/snapshots/\(snapshotID)") == expected)
                #expect(try await status(.DELETE, "/api/volumes/\(volumeID)") == expected)
            }
        }
    }
}
