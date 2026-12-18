import Fluent
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// Per-sandbox instance identity (STR-166), the twin of
/// `VMInstanceIdentityTests`: every sandbox is an IAM principal, named by a
/// `workload_registrations` row created in its create transaction and destroyed
/// with it. Unconditional for the VM reason — a registration carries no grants.
///
/// The fork half (a fork is a new principal, STR-173) lives beside the other
/// fork-admission tests in `SandboxTests`.
@Suite("Sandbox Instance Identity Tests", .serialized, .postgresFixture)
final class SandboxInstanceIdentityTests {

    private func withIdentityTestApp(
        _ test: (Application, User, Organization, Project, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "sandboxidentity", email: "sandboxidentity@example.com",
                displayName: "Sandbox Identity User", isSystemAdmin: false)
            let org = try await builder.createOrganization(name: "Sandbox Identity Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)
            let project = try await builder.createProject(
                name: "Sandbox Identity Project", description: "Sandbox identity tests",
                organization: org)
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, user, org, project, token)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private typealias AcceptedSandbox = AcceptedMutation<SandboxDetailResponse>

    private func createSandbox(
        _ app: Application, project: Project, token: String, name: String
    ) async throws -> SandboxDetailResponse {
        var accepted: AcceptedSandbox?
        try await app.test(.POST, "/api/sandboxes") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            try req.content.encode([
                "name": name,
                "image": "ghcr.io/acme/worker:v3",
                "projectId": project.id!.uuidString,
            ])
        } afterResponse: { res in
            #expect(res.status == .accepted)
            accepted = try res.content.decode(AcceptedSandbox.self)
        }
        return try #require(accepted?.resource)
    }

    private func registration(forSandbox id: UUID, on db: any Database) async throws -> WorkloadRegistration? {
        try await WorkloadRegistration.query(on: db).filter(\.$sandbox.$id == id).first()
    }

    @Test("Creating a sandbox registers exactly one workload principal naming it")
    func createRegistersTheSandbox() async throws {
        try await withIdentityTestApp { app, user, org, project, token in
            let created = try await self.createSandbox(app, project: project, token: token, name: "principal")
            let sandboxID = try #require(created.id)

            let rows = try await WorkloadRegistration.query(on: app.db)
                .filter(\.$sandbox.$id == sandboxID).all()
            #expect(rows.count == 1)
            let row = try #require(rows.first)
            #expect(row.kind == .workload)
            #expect(row.$vm.id == nil)
            #expect(row.$organization.id == org.id)
            #expect(row.createdBy == user.id)
            #expect(row.displayName == nil)
            // Lowercased, for the reason `GuestIdentity.path(forVM:)` gives.
            #expect(
                row.spiffeID
                    == "spiffe://\(PlatformTrustDomain.current)/sandbox/\(sandboxID.uuidString.lowercased())")
            #expect(created.spiffeId == row.spiffeID)

            // A name, not a grant: the principal holds nothing at birth.
            let held = try await RoleBinding.query(on: app.db)
                .filter(\.$principalType == IAMPrincipalType.workload.rawValue)
                .filter(\.$principalID == row.requireID())
                .count()
            #expect(held == 0)
        }
    }

    @Test("The detail and the list report the same identity")
    func readSurfacesReportTheIdentity() async throws {
        try await withIdentityTestApp { app, _, _, project, token in
            let created = try await self.createSandbox(app, project: project, token: token, name: "reads")
            let sandboxID = try #require(created.id)
            let spiffeID = try #require(try await self.registration(forSandbox: sandboxID, on: app.db)?.spiffeID)

            try await app.test(.GET, "/api/sandboxes/\(sandboxID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let detail = try res.content.decode(SandboxDetailResponse.self)
                #expect(detail.spiffeId == spiffeID)
            }
            try await app.test(.GET, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let page = try res.content.decode(PagedResponse<SandboxDetailResponse>.self)
                #expect(page.items.first { $0.id == sandboxID }?.spiffeId == spiffeID)
            }
        }
    }

    @Test("The registry names the sandbox by its current name and filters sandbox-owned rows")
    func registrySurfacesSandboxRows() async throws {
        try await withIdentityTestApp { app, _, org, project, token in
            let admin = try await TestDataBuilder(db: app.db).createUser(
                username: "sandboxregistryadmin", email: "sandboxregistryadmin@example.com",
                displayName: "Registry Admin", isSystemAdmin: true)
            let adminToken = try await admin.generateAPIKey(on: app.db)

            let created = try await self.createSandbox(app, project: project, token: token, name: "before")
            let sandboxID = try #require(created.id)
            let sandbox = try #require(try await Sandbox.find(sandboxID, on: app.db))
            sandbox.name = "after"
            try await sandbox.save(on: app.db)

            let unrelated = WorkloadRegistration(
                spiffeID: "spiffe://\(PlatformTrustDomain.current)/workload/unrelated",
                kind: .workload, organizationID: try org.requireID(), displayName: "unrelated")
            try await unrelated.save(on: app.db)

            struct RegistrationBody: Content {
                let spiffeId: String
                let vmId: UUID?
                let sandboxId: UUID?
                let displayName: String?
            }
            struct PagedRegistrations: Content {
                let items: [RegistrationBody]
                let total: Int
            }

            try await app.test(.GET, "/api/workload-registrations?sandboxOwned=true") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let page = try res.content.decode(PagedRegistrations.self)
                #expect(page.total == 1)
                let row = try #require(page.items.first)
                #expect(row.sandboxId == sandboxID)
                #expect(row.vmId == nil)
                #expect(row.displayName == "after")
            }
            try await app.test(.GET, "/api/workload-registrations?sandboxOwned=false&kind=workload") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let page = try res.content.decode(PagedRegistrations.self)
                #expect(page.items.allSatisfy { $0.sandboxId == nil })
                #expect(page.items.contains { $0.displayName == "unrelated" })
            }
        }
    }

    @Test("One registration cannot name both a VM and a sandbox")
    func registrationNamesAtMostOneGuest() async throws {
        try await withIdentityTestApp { app, _, org, project, _ in
            let builder = TestDataBuilder(db: app.db)
            let vm = try await builder.createVM(name: "guest-vm", project: project)
            let sandbox = try await builder.createSandbox(name: "guest-sandbox", project: project)
            let row = WorkloadRegistration(
                spiffeID: "spiffe://\(PlatformTrustDomain.current)/workload/two-guests",
                kind: .workload, organizationID: try org.requireID(),
                vmID: try vm.requireID(), sandboxID: try sandbox.requireID())
            await #expect(throws: (any Error).self) {
                try await row.save(on: app.db)
            }
        }
    }

    @Test("Reaping a sandbox removes its identity and the grants that principal held")
    func reapRemovesTheIdentityAndItsBindings() async throws {
        try await withIdentityTestApp { app, user, org, project, _ in
            let sandbox = try await TestDataBuilder(db: app.db).createSandbox(name: "doomed", project: project)
            let sandboxID = try sandbox.requireID()
            let row = try await GuestIdentity.register(
                sandboxID: sandboxID, organizationID: try org.requireID(), createdBy: user.id,
                configuration: app.controlPlaneConfiguration, on: app.db)
            let registrationID = try row.requireID()
            try await RoleBindingService.grant(
                principalType: .workload, principalID: registrationID, role: .viewer,
                nodeType: .project, nodeID: try project.requireID(), createdBy: user.id, on: app.db)

            let bystander = WorkloadRegistration(
                spiffeID: "spiffe://\(PlatformTrustDomain.current)/workload/bystander",
                kind: .workload, organizationID: try org.requireID())
            try await bystander.save(on: app.db)
            let bystanderID = try bystander.requireID()
            try await RoleBindingService.grant(
                principalType: .workload, principalID: bystanderID, role: .viewer,
                nodeType: .project, nodeID: try project.requireID(), createdBy: user.id, on: app.db)

            sandbox.setFixtureDesiredStatus(.absent)
            try await sandbox.save(on: app.db)
            #expect(try await Sandbox.reap(sandbox, on: app.db, app: app))

            #expect(try await WorkloadRegistration.find(registrationID, on: app.db) == nil)
            func bindingCount(_ principalID: UUID) async throws -> Int {
                try await RoleBinding.query(on: app.db)
                    .filter(\.$principalType == IAMPrincipalType.workload.rawValue)
                    .filter(\.$principalID == principalID)
                    .count()
            }
            #expect(try await bindingCount(registrationID) == 0)
            #expect(try await bindingCount(bystanderID) == 1)
        }
    }

    @Test("The backfill registers a pre-existing sandbox exactly once")
    func backfillRoundTrip() async throws {
        try await withIdentityTestApp { app, _, org, project, _ in
            let builder = TestDataBuilder(db: app.db)
            let legacy = try await builder.createSandbox(name: "legacy", project: project)
            let legacyID = try legacy.requireID()
            #expect(try await self.registration(forSandbox: legacyID, on: app.db) == nil)

            let migration = AddSandboxWorkloadRegistrations()
            try await migration.revert(on: app.db)
            try await migration.prepare(on: app.db)
            let row = try #require(try await self.registration(forSandbox: legacyID, on: app.db))
            #expect(row.$organization.id == org.id)
            #expect(
                row.spiffeID == GuestIdentity.spiffeID(forSandbox: legacyID, trustDomain: PlatformTrustDomain.current))
            let count = try await WorkloadRegistration.query(on: app.db)
                .filter(\.$sandbox.$id == legacyID).count()
            #expect(count == 1)
        }
    }
}
