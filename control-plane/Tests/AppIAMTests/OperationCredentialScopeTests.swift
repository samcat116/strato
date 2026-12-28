import AppTestSupport
import Fluent
import Testing
import Vapor
import VaporTesting

@testable import App

/// STR-584: a credential limited to one node follows the operations that ran
/// under that node, and no others.
@Suite("Operation Credential Scope", .serialized, .postgresFixture)
struct OperationCredentialScopeTests {
    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let user: User
        let organization: Organization
        let project: Project
        let otherProject: Project
        let vm: VM
        let otherVM: VM

        /// A key of `user` limited to `actions`, and to `node` if there is one.
        func key(
            for user: User? = nil, actions: [String] = ["*"], limitedTo node: IAMNode?
        ) async throws -> String {
            try await (user ?? self.user).generateAPIKey(
                on: app.db,
                restriction: try .validated(
                    actions: actions, nodeType: node?.type.rawValue, nodeID: node?.id))
        }

        func projectKey(for user: User? = nil) async throws -> String {
            try await key(for: user, limitedTo: IAMNode(type: .project, id: try project.requireID()))
        }

        func command(on vm: VM, storingProject: Bool = true) async throws -> UUID {
            let execution = VMCommandExecution(
                vmID: try vm.requireID(), actor: try .user(user.requireID()), agentKey: "agent-key",
                deadline: Date().addingTimeInterval(60),
                projectID: storingProject ? vm.$project.id : nil)
            try await execution.create(command: ["/bin/true"], on: app.db)
            return try execution.requireID()
        }

        /// The request a delete records, optionally with the VM row removed as
        /// the finished delete leaves it.
        func delete(_ vm: VM, finished: Bool) async throws -> UUID {
            let event = try await ResourceEvent.record(
                .delete, resourceKind: .virtualMachine, resourceID: try vm.requireID(),
                actor: .user(try user.requireID()), on: app.db)
            if finished { try await vm.delete(on: app.db) }
            return try event.requireID()
        }

        func status(of operationID: UUID, token: String) async throws -> HTTPStatus {
            var status = HTTPStatus.internalServerError
            try await app.test(.GET, "/api/operations/\(operationID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: {
                status = $0.status
            }
            return status
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withProjectApp(prefix: "op-scope") { app, builder, project in
            let otherProject = try await builder.createProject(
                name: "Other Project", description: "d", organization: project.organization)
            try await test(
                Fixture(
                    app: app, builder: builder, user: project.user, organization: project.organization,
                    project: project.project, otherProject: otherProject,
                    vm: try await builder.createVM(name: "scope-vm", project: project.project),
                    otherVM: try await builder.createVM(name: "other-vm", project: otherProject)))
        }
    }

    @Test("A project key follows a command its owner started in the project, and none outside it")
    func ownCommandFollowsTheProject() async throws {
        try await withFixture { fixture in
            let inside = try await fixture.command(on: fixture.vm)
            let outside = try await fixture.command(on: fixture.otherVM)
            let token = try await fixture.projectKey()

            #expect(try await fixture.status(of: inside, token: token) == .ok)
            #expect(try await fixture.status(of: outside, token: token) == .forbidden)

            // The command's own record names the project, so it stays readable
            // after the VM is gone.
            try await fixture.vm.delete(on: fixture.app.db)
            #expect(try await fixture.status(of: inside, token: token) == .ok)
        }
    }

    @Test("A key reads its owner's command result only when it covers running commands")
    func commandResultNeedsTheCommandAction() async throws {
        try await withFixture { fixture in
            let command = try await fixture.command(on: fixture.vm)
            let delete = try await fixture.delete(fixture.vm, finished: true)
            let project = IAMNode(type: .project, id: try fixture.project.requireID())

            for node in [project, nil] {
                let reader = try await fixture.key(actions: ["vm:read"], limitedTo: node)
                let runner = try await fixture.key(actions: ["vm:runCommand"], limitedTo: node)
                #expect(try await fixture.status(of: command, token: reader) == .forbidden)
                #expect(try await fixture.status(of: command, token: runner) == .ok)
                // A delete's answer is only its status, so any action will do.
                #expect(try await fixture.status(of: delete, token: reader) == .ok)
            }
        }
    }

    @Test("A project key follows a finished delete its owner started in the project, and none outside it")
    func ownFinishedDeleteFollowsTheProject() async throws {
        try await withFixture { fixture in
            let inside = try await fixture.delete(fixture.vm, finished: true)
            let outside = try await fixture.delete(fixture.otherVM, finished: true)
            let token = try await fixture.projectKey()

            #expect(try await fixture.status(of: inside, token: token) == .ok)
            #expect(try await fixture.status(of: outside, token: token) == .forbidden)
        }
    }

    @Test("A key limited to the organization or to the VM itself follows the operation too")
    func widerAndNarrowerNodesFollow() async throws {
        try await withFixture { fixture in
            let organizationKey = try await fixture.key(
                limitedTo: IAMNode(type: .organization, id: try fixture.organization.requireID()))
            let vmKey = try await fixture.key(
                limitedTo: IAMNode(type: .virtualMachine, id: try fixture.vm.requireID()))
            let otherVMKey = try await fixture.key(
                limitedTo: IAMNode(type: .virtualMachine, id: try fixture.otherVM.requireID()))
            let operation = try await fixture.delete(fixture.vm, finished: true)

            #expect(try await fixture.status(of: operation, token: organizationKey) == .ok)
            #expect(try await fixture.status(of: operation, token: vmKey) == .ok)
            #expect(try await fixture.status(of: operation, token: otherVMKey) == .forbidden)
        }
    }

    @Test("Someone else's operation needs a role, within the key's project")
    func otherPeoplesOperationsNeedARole() async throws {
        try await withFixture { fixture in
            let colleague = try await fixture.builder.createUser(
                username: "op-scope-colleague", email: "op-scope-colleague@example.com")
            let outsider = try await fixture.builder.createUser(
                username: "op-scope-outsider", email: "op-scope-outsider@example.com")
            for project in [fixture.project, fixture.otherProject] {
                try await RoleBindingService.grant(
                    principalType: .user, principalID: try colleague.requireID(), role: .viewer,
                    nodeType: .project, nodeID: try project.requireID(), createdBy: nil, on: fixture.app.db)
            }
            let colleagueKey = try await fixture.projectKey(for: colleague)
            let outsiderKey = try await fixture.projectKey(for: outsider)

            let inside = try await fixture.delete(fixture.vm, finished: false)
            let outside = try await fixture.delete(fixture.otherVM, finished: false)
            let command = try await fixture.command(on: fixture.vm)

            #expect(try await fixture.status(of: inside, token: colleagueKey) == .ok)
            #expect(try await fixture.status(of: outside, token: colleagueKey) == .forbidden)
            #expect(try await fixture.status(of: inside, token: outsiderKey) == .forbidden)
            // Reading a VM is not enough to read a command's output.
            #expect(try await fixture.status(of: command, token: colleagueKey) == .forbidden)
        }
    }

    @Test("A command without a recorded project is refused to a limited key only")
    func commandWithoutProjectIsRefused() async throws {
        try await withFixture { fixture in
            let command = try await fixture.command(on: fixture.vm, storingProject: false)

            #expect(try await fixture.status(of: command, token: try await fixture.projectKey()) == .forbidden)
            let unrestricted = try await fixture.user.generateAPIKey(on: fixture.app.db)
            #expect(try await fixture.status(of: command, token: unrestricted) == .ok)
        }
    }

    @Test("The migration records the project of commands whose VM still exists")
    func migrationBackfillsTheProject() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            let command = try await fixture.command(on: fixture.vm)
            let orphan = try await fixture.command(on: fixture.otherVM)
            try await fixture.otherVM.delete(on: db)

            let migration = AddProjectToVMCommandExecutions()
            try await migration.revert(on: db)
            try await migration.prepare(on: db)

            let expected = try fixture.project.requireID()
            #expect(try await VMCommandExecution.find(command, on: db)?.projectID == expected)
            #expect(try #require(try await VMCommandExecution.find(orphan, on: db)).projectID == nil)
        }
    }

    @Test("A refusal outside the key's node names the credential in the decision log")
    func refusalIsRecorded() async throws {
        try await withFixture { fixture in
            fixture.app.iamDecisionLogConfig.recordDecisions = true
            let outside = try await fixture.command(on: fixture.otherVM)
            #expect(try await fixture.status(of: outside, token: try await fixture.projectKey()) == .forbidden)

            await fixture.app.iamDecisionRecorder.flush()
            let rows = try await IAMDecisionLog.query(on: fixture.app.db)
                .filter(\.$decision == "credential_restricted")
                .all()
            #expect(rows.count == 1)
            #expect(rows.first?.credentialType == "api_key")
        }
    }
}
