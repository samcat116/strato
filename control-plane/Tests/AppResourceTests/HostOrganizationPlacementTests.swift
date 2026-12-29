import AppTestSupport
import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// Which hosts a project's workloads may land on (#1943). Whoever enrolled a
/// host can read what is placed on it, so another organization's never counts,
/// however much room it has.
@Suite("Placement by organization", .serialized, .postgresFixture)
struct HostOrganizationPlacementTests {

    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let user: User
        let organization: Organization
        let project: Project
        let otherOrganization: Organization

        /// A host that can run every kind of workload.
        func registerHost(_ name: String, for scope: OrganizationScope) async throws -> String {
            try await builder.registerAgent(
                on: app, named: name, architecture: .current,
                hypervisors: [
                    HypervisorSupport(type: .qemu, available: true, accelerated: true, supportsVolumeIOLimits: true),
                    HypervisorSupport(type: .firecracker, available: true, accelerated: true),
                ],
                sandboxCapable: true, organizationScope: scope)
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "tenant", email: "tenant@example.com")
            let organization = try await builder.createOrganization(name: "Tenant")
            try await builder.addUserToOrganization(user: user, organization: organization, role: "admin")
            user.currentOrganizationId = organization.id
            try await user.save(on: app.db)
            try await test(
                Fixture(
                    app: app, builder: builder, user: user, organization: organization,
                    project: try await builder.createProject(
                        name: "Apps", description: "Tenant apps", organization: organization),
                    otherOrganization: try await builder.createOrganization(name: "Neighbor")))
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("A project is served by hosts of its organization and of the folders above it")
    func scopesThatServeAProject() async throws {
        try await withFixture { fixture in
            let folder = try await fixture.builder.createOU(
                name: "Research", description: "", organization: fixture.organization)
            let inner = try await fixture.builder.createOU(
                name: "Lab", description: "", organization: fixture.organization, parentOU: folder)
            let sibling = try await fixture.builder.createOU(
                name: "Sales", description: "", organization: fixture.organization)
            let nested = try await fixture.builder.createProject(name: "Nested", description: "", ou: inner)

            _ = try await fixture.registerHost("org", for: .organization(fixture.organization.requireID()))
            _ = try await fixture.registerHost("folder", for: .organizationalUnit(folder.requireID()))
            _ = try await fixture.registerHost("inner", for: .organizationalUnit(inner.requireID()))
            _ = try await fixture.registerHost("sibling", for: .organizationalUnit(sibling.requireID()))
            _ = try await fixture.registerHost("neighbor", for: .organization(fixture.otherOrganization.requireID()))
            let unowned = try await fixture.registerHost(
                "unowned", for: .organization(fixture.organization.requireID()))
            let row = try #require(await Agent.find(UUID(uuidString: unowned), on: fixture.app.db))
            row.organizationScope = nil
            try await row.save(on: fixture.app.db)

            func hosts(for project: Project) async throws -> Set<String> {
                let agents = try await fixture.app.workloadPlacement.schedulableAgentsFromDatabase(
                    serving: project.requireID())
                return Set(agents.map(\.name))
            }
            #expect(try await hosts(for: nested) == ["org", "folder", "inner"])
            #expect(try await hosts(for: fixture.project) == ["org"])
            let gone = await fixture.app.workloadPlacement.schedulableAgentsFromDatabase(serving: UUID())
            #expect(gone.isEmpty)
        }
    }

    @Test("A sandbox waits rather than land on another organization's host")
    func sandboxStaysHome() async throws {
        try await withFixture { fixture in
            _ = try await fixture.registerHost("neighbor", for: .organization(fixture.otherOrganization.requireID()))
            let sandbox = try await fixture.builder.createSandbox(name: "job", project: fixture.project)

            await #expect(throws: (any Error).self) {
                try await fixture.app.workloadPlacement.createSandbox(sandbox: sandbox, db: fixture.app.db)
            }
            #expect(try await Sandbox.find(sandbox.id, on: fixture.app.db)?.hypervisorId == nil)

            let own = try await fixture.registerHost("own", for: .organization(fixture.organization.requireID()))
            try await fixture.app.workloadPlacement.createSandbox(sandbox: sandbox, db: fixture.app.db)
            #expect(try await Sandbox.find(sandbox.id, on: fixture.app.db)?.hypervisorId == own)
        }
    }

    @Test("A volume is never created on another organization's host")
    func volumeStaysHome() async throws {
        struct Create: Content {
            let name: String
            let projectId: UUID
            let sizeGB: Int
        }
        try await withFixture { fixture in
            _ = try await fixture.registerHost("neighbor", for: .organization(fixture.otherOrganization.requireID()))
            let token = try await fixture.user.generateAPIKey(on: fixture.app.db)

            func create(_ name: String) async throws -> [String] {
                try await fixture.app.test(.POST, "/api/volumes") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        Create(name: name, projectId: fixture.project.requireID(), sizeGB: 1))
                } afterResponse: { res in
                    #expect(res.status == .accepted)
                }
                let volume = try #require(
                    await Volume.query(on: fixture.app.db).filter(\.$name == name).first())
                return try await VolumeReplica.query(on: fixture.app.db)
                    .filter(\.$volume.$id == volume.requireID()).all().map(\.agentId)
            }

            #expect(try await create("homeless").isEmpty)
            let own = try await fixture.registerHost("own", for: .organization(fixture.organization.requireID()))
            #expect(try await create("housed") == [own])
        }
    }
}
