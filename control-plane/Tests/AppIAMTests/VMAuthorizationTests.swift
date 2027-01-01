import Fluent
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Regression tests for issue #163 (the middleware guarded `/vms` while VM
/// routes live under `/api/vms`, so per-object authorization was dead code),
/// updated for the #482 cutover: authorization is now the Cedar evaluator
/// answering from `role_bindings`, so denial is the *absence of a binding*
/// rather than a mock verdict, and an unclassified path is denied outright by
/// the default-deny middleware.
@Suite("VM Authorization Tests", .serialized, .postgresFixture)
final class VMAuthorizationTests {

    /// Boots a configured test app with a non-admin org *member* (bare
    /// membership carries no role binding, so they can list but not read any
    /// VM), plus an org, a project, and one VM.
    private func withVMTestApp(
        _ test: (Application, User, VM, Project, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "vmauthuser",
                email: "vmauth@example.com",
                displayName: "VM Auth User"
            )
            let org = try await builder.createOrganization(name: "VM Auth Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "member")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)

            let project = try await builder.createProject(
                name: "VM Auth Project",
                description: "Project for VM authorization tests",
                organization: org
            )
            let vm = try await builder.createVM(name: "auth-vm", project: project)
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, user, vm, project, token)

        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    /// Grant `role` to `user` on `project` — the binding the evaluator answers
    /// from.
    private func grant(_ role: IAMRole, to user: User, onProject project: Project, app: Application)
        async throws
    {
        try await RoleBindingService.grant(
            principalType: .user,
            principalID: user.id!,
            role: role,
            nodeType: .project,
            nodeID: project.id!,
            createdBy: nil,
            on: app.db
        )
    }

    @Test("GET /api/vms?organization_id= narrows the list to that org's projects")
    func indexFilteredByOrganization() async throws {
        try await withVMTestApp { app, user, vm, project, token in
            // Visibility comes from a viewer binding on the project; the VM in
            // another organization's project stays invisible because no
            // binding reaches it.
            try await self.grant(.viewer, to: user, onProject: project, app: app)

            let builder = TestDataBuilder(db: app.db)
            let otherOrg = try await builder.createOrganization(name: "Other VM Org")
            let otherProject = try await builder.createProject(
                name: "Other VM Project", description: "elsewhere", organization: otherOrg)
            _ = try await builder.createVM(name: "other-vm", project: otherProject)

            let orgID = try #require(user.currentOrganizationId)
            try await app.test(.GET, "/api/vms?organization_id=\(orgID.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let vms = try res.content.decode(PagedResponse<VMDetailResponse>.self).items
                #expect(vms.map(\.name) == [vm.name])
            }
        }
    }

    @Test("A member reads a VM and its logs only once a binding reaches it")
    func readTakesABinding() async throws {
        try await withVMTestApp { app, user, vm, project, token in
            func status(_ path: String) async throws -> HTTPStatus {
                var status = HTTPStatus.internalServerError
                try await app.test(.GET, path) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    status = res.status
                }
                return status
            }

            // Bare org membership grants org:read + project:create only — no
            // vm:read anywhere.
            #expect(try await status("/api/vms/\(vm.id!)") == .forbidden)
            #expect(try await status("/api/vms/\(vm.id!)/logs") == .forbidden)

            try await self.grant(.viewer, to: user, onProject: project, app: app)
            #expect(try await status("/api/vms/\(vm.id!)") == .ok)
        }
    }

    @Test("GET /api/vms/:id returns 404 for an unknown or deleted VM, before object authorization")
    func showMissingVMReturnsNotFound() async throws {
        try await withVMTestApp { app, user, vm, project, token in
            try await self.grant(.viewer, to: user, onProject: project, app: app)
            let deletedVMID = try vm.requireID()

            // Model the finalizer's terminal delete state: the caller could
            // read this VM before its row was reaped and keeps polling the same
            // URL afterward.
            vm.desiredStatus = .absent
            try await vm.save(on: app.db)
            #expect(try await VM.reap(vm, on: app.db, app: app))
            #expect(try await VM.find(deletedVMID, on: app.db) == nil)

            let admin = try await TestDataBuilder(db: app.db).createUser(
                username: "vmauthadmin", email: "vmauthadmin@example.com", isSystemAdmin: true)
            let adminToken = try await admin.generateAPIKey(on: app.db)

            app.iamDecisionLogConfig.recordDecisions = true
            for (name, vmID, caller) in [("deleted", deletedVMID, token), ("unknown", UUID(), adminToken)] {
                try await app.test(.GET, "/api/vms/\(vmID)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: caller)
                } afterResponse: { res in
                    #expect(res.status == .notFound, "\(name) VM")
                }

                await app.iamDecisionRecorder.flush()
                let objectDecisions = try await IAMDecisionLog.query(on: app.db)
                    .filter(\.$nodeID == vmID)
                    .count()
                #expect(objectDecisions == 0, "\(name) VM")
            }
        }
    }

    // MARK: - Direct middleware tests
    //
    // These isolate `AuthorizationMiddleware` from the route handlers. It
    // leaves the decision on `/api/vms` to the handler (#1999), but doesn't let
    // one answer without a decision, and it denies unclassified paths.

    /// A `next` responder that succeeds without deciding anything, standing in
    /// for a route handler that forgot its check.
    private struct OKResponder: AsyncResponder {
        func respond(to request: Request) async throws -> Response {
            Response(status: .ok)
        }
    }

    private func runMiddleware(
        _ app: Application,
        user: User,
        path: String,
        method: HTTPMethod = .GET
    ) async throws -> Response {
        let req = Request(
            application: app,
            method: method,
            url: URI(path: path),
            on: app.eventLoopGroup.next()
        )
        req.auth.login(user)
        return try await AuthorizationMiddleware().respond(to: req, chainingTo: OKResponder())
    }

    @Test("A VM handler that answers without a decision fails, also for someone who may read the VM")
    func middlewareRefusesUndecidedAnswer() async throws {
        try await withVMTestApp { app, user, vm, project, _ in
            try await self.grant(.viewer, to: user, onProject: project, app: app)
            for method in [HTTPMethod.GET, .PUT, .DELETE] {
                let error = await #expect(throws: Abort.self) {
                    _ = try await self.runMiddleware(app, user: user, path: "/api/vms/\(vm.id!)", method: method)
                }
                #expect(error?.status == .internalServerError)
            }
        }
    }

    @Test("Middleware denies the unclassified bare /vms prefix outright")
    func middlewareDeniesBareVmsPrefix() async throws {
        try await withVMTestApp { app, user, vm, project, _ in
            // Issue #163's bug was `/vms` slipping through unguarded. Under
            // default-deny (#482) the failure mode is gone structurally: a
            // path outside every route class is denied even for a user who
            // could read the VM through the real route.
            try await self.grant(.viewer, to: user, onProject: project, app: app)
            await #expect(throws: Abort.self) {
                _ = try await self.runMiddleware(app, user: user, path: "/vms/\(vm.id!)")
            }
        }
    }
}
