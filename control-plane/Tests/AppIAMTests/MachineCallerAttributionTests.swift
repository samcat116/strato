import AppTestSupport
import Fluent
import Testing
import Vapor
import VaporTesting

@testable import App

/// Who acted is recorded for any caller (#1998): a service account or a
/// workload is named where a person would be.
@Suite("Machine Caller Attribution", .serialized, .postgresFixture)
struct MachineCallerAttributionTests {
    private struct Fixture {
        let app: Application
        let project: Project
        let organization: Organization
        let account: ServiceAccount

        /// A request that a machine made with a verified certificate.
        func request(as principal: IAMPrincipal, _ method: HTTPMethod = .POST, path: String = "/api/vms") throws
            -> Request
        {
            let request = Request(
                application: app, method: method, url: URI(path: path), on: app.eventLoopGroup.any())
            request.authenticatedWorkload = AuthenticatedWorkload(
                spiffeID: SPIFFEIdentity(trustDomain: "strato.local", path: "/ci/deployer"),
                resolved: .serviceAccount(id: principal.id), principal: principal,
                expiresAt: Date().addingTimeInterval(300))
            return request
        }

        func accountPrincipal() throws -> IAMPrincipal { .serviceAccount(try account.requireID()) }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withProjectApp(prefix: "machine-caller") { app, _, project in
            let account = ServiceAccount(name: "deployer", projectID: try project.project.requireID())
            try await account.save(on: app.db)
            try await test(
                Fixture(app: app, project: project.project, organization: project.organization, account: account))
        }
    }

    @Test("A sandbox that a service account creates names the account in its history")
    func createdByServiceAccount() async throws {
        try await withFixture { fixture in
            let request = try fixture.request(as: fixture.accountPrincipal(), path: "/api/sandboxes")
            let sandbox = try await TestDataBuilder(db: fixture.app.db).createSandbox(
                name: "nightly-build", project: fixture.project)

            _ = try await request.resourceMutation.accept(
                .create, on: sandbox, actor: request.requireMutationActor(),
                dispatch: .stateSync, on: request.db, app: fixture.app
            ) { _ in }

            let event = try #require(
                try await ResourceEvent.query(on: fixture.app.db)
                    .filter(\.$resourceID == sandbox.requireID()).first())
            #expect(event.mutation == .create)
            #expect(try event.actor == .serviceAccount(fixture.account.requireID()))
            // Columns that reference `users` can't hold a machine.
            #expect(request.actingUserID == nil)
        }
    }

    @Test("A command keeps the machine that started it")
    func commandStartedByServiceAccount() async throws {
        try await withFixture { fixture in
            let principal = try fixture.accountPrincipal()
            let execution = VMCommandExecution(
                vmID: UUID(), actor: principal, agentKey: "agent-key", deadline: Date())
            #expect(execution.actor == MutationActor(principal: principal))
            #expect(await execution.auditActorMetadata(on: fixture.app.db)["actorName"] == "deployer")

            let byPerson = VMCommandExecution(
                vmID: UUID(), actor: .user(UUID()), agentKey: "agent-key", deadline: Date())
            #expect(await byPerson.auditActorMetadata(on: fixture.app.db).isEmpty)
        }
    }

    @Test("The audit log names the service account next to its SPIFFE ID")
    func auditNamesServiceAccount() async throws {
        try await withFixture { fixture in
            let request = try fixture.request(as: fixture.accountPrincipal())
            await request.recordAPIRequestAudit(status: .forbidden)
            await fixture.app.audit.flush()

            let event = try #require(
                try await AuditEvent.query(on: fixture.app.db)
                    .filter(\.$username == "spiffe://strato.local/ci/deployer").first())
            #expect(event.userID == nil)
            #expect(event.metadata?["actorType"] == "service_account")
            #expect(try event.metadata?["actorId"] == fixture.account.requireID().uuidString)
            #expect(event.metadata?["actorName"] == "deployer")
        }
    }

    @Test("A workload goes by its VM's name, then its label, then its SPIFFE ID")
    func workloadNames() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            let vm = try await TestDataBuilder(db: db).createVM(name: "web-1", project: fixture.project)
            let organizationID = try fixture.organization.requireID()
            let onVM = WorkloadRegistration(
                spiffeID: "spiffe://strato.local/vm/web-1", kind: .workload, organizationID: organizationID,
                displayName: "ignored", vmID: try vm.requireID())
            let labeled = WorkloadRegistration(
                spiffeID: "spiffe://strato.local/ci/runner", kind: .workload, organizationID: organizationID,
                displayName: "CI runner")
            let bare = WorkloadRegistration(
                spiffeID: "spiffe://strato.local/cron", kind: .workload, organizationID: organizationID)
            for registration in [onVM, labeled, bare] { try await registration.save(on: db) }

            let principals = try [onVM, labeled, bare].map { IAMPrincipal.workload(try $0.requireID()) }
            let gone = IAMPrincipal.serviceAccount(UUID())
            let names = try await MachinePrincipalNames.names(of: principals + [gone], on: db)
            #expect(principals.map { names[$0] } == ["web-1", "CI runner", "spiffe://strato.local/cron"])
            #expect(names[gone] == nil)
        }
    }

    @Test("The decision log names a machine and leaves people and deleted machines as they are")
    func decisionLogNamesMachines() async throws {
        try await withFixture { fixture in
            let admin = try await TestDataBuilder(db: fixture.app.db).createUser(
                username: "log-admin", email: "log-admin@example.com", displayName: "Log Admin", isSystemAdmin: true)
            let token = try await admin.generateAPIKey(on: fixture.app.db)
            let known = try fixture.accountPrincipal().subject
            let gone = IAMPrincipal.serviceAccount(UUID()).subject
            let person = UUID().uuidString
            for subject in [known, gone, person] {
                let entry = IAMDecisionLog()
                entry.subject = subject
                entry.action = "vm:naming-test"
                entry.decision = "deny"
                entry.path = "/api/vms"
                entry.method = "POST"
                try await entry.save(on: fixture.app.db)
            }

            try await fixture.app.test(.GET, "/api/iam/decision-logs") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { response in
                #expect(response.status == .ok)
                let entries = try response.content.decode([IAMDecisionLogController.DecisionLogDTO].self)
                    .filter { $0.action == "vm:naming-test" }
                let names = Dictionary(uniqueKeysWithValues: entries.map { ($0.subject, $0.subjectName) })
                #expect(names == [known: "deployer", gone: nil, person: nil])
            }
        }
    }
}
