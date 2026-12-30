import AppTestSupport
import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import App

/// Service accounts as system admins (#2212). The admins of an account's project
/// decide how it signs in, so they must not get to one that is system admin.
@Suite("Service accounts as system admins", .serialized, .postgresFixture)
struct SystemAdminServiceAccountTests {
    private static var trust: [String: Any] {
        [
            "name": "ci", "issuer": "https://token.actions.githubusercontent.com",
            "subject": "repo:acme@1/deploy@2:ref:refs/heads/main",
        ]
    }

    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let organization: Organization
        let project: Project
        let account: ServiceAccount
        let registration: UUID
        /// System admin.
        let root: String
        let rootID: UUID
        /// Administers the organization with the account's project.
        let olga: String
        /// The account itself.
        let robot: String

        var accountPath: String { "/api/service-accounts/\(account.id!)" }

        func policy(for type: String, _ id: UUID, _ changes: [String: Any] = [:]) -> [String: Any] {
            [
                "name": "robot-runs-it", "effect": "allow", "permissions": ["system-admin"],
                "who": [["type": type, "id": id.uuidString]],
                "where": [["type": "platform", "id": IAMNode.platform.id.uuidString]],
            ].merging(changes) { $1 }
        }

        @discardableResult
        func makeSystemAdmin(_ changes: [String: Any] = [:]) async throws -> AccessPolicyController.Policy {
            let confirmed = try await ["confirmedSignIns": signIns()].merging(changes) { $1 }
            let body = try policy(for: "service_account", account.requireID(), confirmed)
            let response = try await app.send(.POST, "/api/policies", json: body, token: root)
            try #require(response.status == .created, "\(response.body.string)")
            return try response.content.decode(AccessPolicyController.Policy.self)
        }

        /// The IDs of what signs in as the account now.
        func signIns() async throws -> [String] {
            try await ServiceAccountSignIn.of([account.requireID()], on: app.db).map(\.id.uuidString)
        }

        func isSystemAdmin() async throws -> Bool {
            try await app.send(.GET, "/api/audit-events", token: robot).status == .ok
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        // Enough connections for a test that holds a lock while others wait for it.
        try await withTestApp(maxConnectionsPerEventLoop: 4) { app in
            // Another suite allows only its own issuer, for the whole process.
            app.controlPlaneConfiguration = try await ControlPlaneConfiguration.load(
                environmentVariables: ProcessInfo.processInfo.environment.merging([
                    "OIDC_DISCOVERY_ALLOWED_HOSTS": "token.actions.githubusercontent.com"
                ]) { $1 }, for: .testing)
            let signer = try TestJWTSVIDSigner()
            app.jwtSVIDAuthorityStore = JWTSVIDAuthorityStore(
                source: MutableJWTAuthoritySource(trustDomain: "strato.local", jwks: signer.jwks),
                audience: "spiffe://strato.local/control-plane", logger: app.logger)
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Acme")
            let root = try await builder.createUser(username: "root", email: "root@example.com", isSystemAdmin: true)
            let olga = try await builder.createUser(username: "olga", email: "olga@example.com")
            try await builder.addUserToOrganization(user: olga, organization: organization, role: "admin")
            let project = try await builder.createProject(name: "Ops", description: "", organization: organization)
            let account = ServiceAccount(name: "robot", projectID: try project.requireID())
            try await account.save(on: app.db)
            let registration = WorkloadRegistration(
                spiffeID: "spiffe://strato.local/ops/robot", kind: .serviceAccount,
                serviceAccountID: try account.requireID())
            try await registration.save(on: app.db)
            try await test(
                Fixture(
                    app: app, builder: builder, organization: organization, project: project, account: account,
                    registration: registration.requireID(), root: root.generateAPIKey(on: app.db),
                    rootID: root.requireID(), olga: olga.generateAPIKey(on: app.db),
                    robot: signer.sign(
                        subject: "spiffe://strato.local/ops/robot", audience: ["spiffe://strato.local/control-plane"])))
        }
    }

    @Test("A policy lets a service account run the whole installation until it ends")
    func runsTheInstallation() async throws {
        try await withFixture { fixture in
            let app = fixture.app
            let other = try await fixture.builder.createOrganization(name: "Other")
            let elsewhere = try await fixture.builder.createProject(
                name: "Theirs", description: "", organization: other)
            let reads = try [
                "/api/audit-events", "/api/organizations/all", "/api/workload-registrations", "/api/workload-identity",
                "/api/policies?where=platform/\(IAMNode.platform.id)", "/api/projects/\(elsewhere.requireID())",
                "/api/users/\(fixture.rootID)",
            ]
            for path in reads {
                #expect(try await app.send(.GET, path, token: fixture.robot).status == .forbidden, "\(path)")
            }

            let policy = try await fixture.makeSystemAdmin()
            for path in reads {
                let answer = try await app.send(.GET, path, token: fixture.robot)
                #expect(answer.status == .ok, "\(path): \(answer.body.string)")
            }
            // What takes a system admin also works where the person who did it is recorded.
            let invited = try await app.send(
                .POST, "/api/users", json: ["username": "ana", "email": "ana@example.com", "displayName": "Ana"],
                token: fixture.robot)
            #expect(invited.status == .ok, "\(invited.body.string)")
            let registered = try await app.send(
                .POST, "/api/workload-registrations",
                json: [
                    "spiffeId": "spiffe://strato.local/ops/job", "organizationId": other.requireID().uuidString,
                ], token: fixture.robot)
            #expect(registered.status == .created, "\(registered.body.string)")

            let holders = try await WhoCanService.whoCan(
                action: "vm:read", node: IAMNode(type: .project, id: elsewhere.requireID()), app: app, on: app.db
            ).principals
            #expect(
                try holders.contains {
                    try $0.source == .systemAdmin && $0.principal.type == .serviceAccount
                        && $0.principal.id == fixture.account.requireID()
                })
            let shown = try await app.send(.GET, fixture.accountPath, token: fixture.olga)
            #expect(try shown.content.decode(ServiceAccountController.ServiceAccountResponse.self).isSystemAdmin)

            try await RoleBinding.query(on: app.db).filter(\.$policyID == policy.id)
                .set(\.$expiresAt, to: Date().addingTimeInterval(-1)).update()
            #expect(try await !fixture.isSystemAdmin())
            // Its project's admins have it back.
            let change = try await app.send(
                .PATCH, fixture.accountPath, json: ["description": "ours"], token: fixture.olga)
            #expect(change.status == .ok, "\(change.body.string)")
        }
    }

    @Test("Whoever makes it system admin sees what signs in as it, and the audit log keeps that")
    func showsSignIns() async throws {
        try await withFixture { fixture in
            let trust = try await fixture.app.send(
                .POST, "\(fixture.accountPath)/oidc-trusts", json: Self.trust, token: fixture.olga)
            #expect(trust.status == .created, "\(trust.body.string)")

            let response = try await fixture.app.send(
                .POST, "/api/policies/preview",
                json: fixture.policy(for: "service_account", fixture.account.requireID()), token: fixture.root)
            #expect(response.status == .ok, "\(response.body.string)")
            struct Preview: Decodable {
                let people: Int
                let machines: Int
                let signIns: [ServiceAccountSignIn]
            }
            let preview = try response.content.decode(Preview.self)
            #expect(preview.people == 0)
            #expect(preview.machines == 1)
            #expect(preview.signIns.map(\.kind) == [.spiffe, .oidc])
            #expect(
                preview.signIns.map(\.identity) == [
                    "spiffe://strato.local/ops/robot", "repo:acme@1/deploy@2:ref:refs/heads/main",
                ])

            try await fixture.makeSystemAdmin()
            let events = try await fixture.app.send(
                .GET, "/api/audit-events?eventType=iam.platform_admin_granted", token: fixture.root)
            #expect(events.body.string.contains("service_account"), "\(events.body.string)")
            #expect(events.body.string.contains("repo:acme@1"), "\(events.body.string)")
        }
    }

    /// Everything that changes who can act as the account, or ends it.
    private enum Way: String, CaseIterable {
        case edit, addSPIFFEID, removeSPIFFEID, addTrust, removeTrust, delete, deleteProject, deleteOrganization
    }

    @Test("Only a system admin can change it, how it signs in or whether it exists", arguments: Way.allCases)
    private func takeover(_ way: Way) async throws {
        try await withFixture { fixture in
            struct Created: Decodable { let id: UUID }
            let added = try await fixture.app.send(
                .POST, "\(fixture.accountPath)/oidc-trusts", json: Self.trust, token: fixture.olga)
            let trust = try added.content.decode(Created.self).id
            let account = fixture.accountPath
            let (method, path, body): (HTTPMethod, String, [String: Any]?) =
                switch way {
                case .edit: (.PATCH, account, ["description": "mine"])
                case .addSPIFFEID: (.POST, "\(account)/registrations", ["spiffeId": "spiffe://strato.local/ops/olga"])
                case .removeSPIFFEID: (.DELETE, "\(account)/registrations/\(fixture.registration)", nil)
                case .addTrust:
                    (.POST, "\(account)/oidc-trusts", Self.trust.merging(["name": "mine"]) { $1 })
                case .removeTrust: (.DELETE, "\(account)/oidc-trusts/\(trust)", nil)
                case .delete: (.DELETE, account, nil)
                case .deleteProject: (.DELETE, "/api/projects/\(fixture.project.id!)", nil)
                case .deleteOrganization: (.DELETE, "/api/organizations/\(fixture.organization.id!)", nil)
                }
            try await fixture.makeSystemAdmin()

            let refused = try await fixture.app.send(method, path, json: body, token: fixture.olga)
            #expect(refused.status == .forbidden, "\(refused.body.string)")
            #expect(refused.body.string.contains("'robot' is system admin"), "\(refused.body.string)")
            #expect(try await fixture.isSystemAdmin())

            let allowed = try await fixture.app.send(method, path, json: body, token: fixture.root)
            #expect((200..<300).contains(allowed.status.code), "\(allowed.body.string)")
            if [.delete, .deleteProject, .deleteOrganization].contains(way) {
                #expect(
                    try await SystemAdmins.bindings(on: fixture.app.db).all().map(\.principalID) == [fixture.rootID])
            }
        }
    }

    @Test("Moving its project gives nobody a way to it")
    func movedProject() async throws {
        try await withFixture { fixture in
            try await fixture.makeSystemAdmin()
            let other = try await fixture.builder.createOrganization(name: "Other")
            let mara = try await fixture.builder.createUser(username: "mara", email: "mara@example.com")
            try await fixture.builder.addUserToOrganization(user: mara, organization: other, role: "admin")
            let move = try await fixture.app.send(
                .POST, "/api/projects/\(fixture.project.id!)/transfer",
                json: ["organizationId": other.requireID().uuidString], token: fixture.root)
            #expect(move.status == .ok, "\(move.body.string)")

            let token = try await mara.generateAPIKey(on: fixture.app.db)
            let refused = try await fixture.app.send(
                .POST, "\(fixture.accountPath)/registrations", json: ["spiffeId": "spiffe://strato.local/ops/mara"],
                token: token)
            #expect(refused.status == .forbidden, "\(refused.body.string)")
            #expect(refused.body.string.contains("'robot' is system admin"), "\(refused.body.string)")
        }
    }

    @Test("A sign-in that is added while it becomes system admin is refused")
    func addedMeanwhile() async throws {
        try await withFixture { fixture in
            let (app, token, path) = (fixture.app, fixture.olga, "\(fixture.accountPath)/registrations")
            let accountID = try fixture.account.requireID()
            // As a save does it, still uncommitted.
            let attempt = try await app.db.transaction { db in
                try await AccessPolicyStore.keep([IAMPrincipal.serviceAccount(accountID)], on: db)
                let policy = AccessPolicy(
                    organizationID: nil, name: "robot-runs-it", effect: .allow,
                    permissions: [SystemAdmins.permission], createdBy: nil)
                try await policy.create(on: db)
                try await AccessPolicyStore.insertNames(
                    of: policy, .init(who: [.serviceAccount(accountID)], places: [.platform]), on: db)
                let attempt = Task {
                    try await app.send(
                        .POST, path, json: ["spiffeId": "spiffe://strato.local/ops/olga"], token: token
                    ).status
                }
                try await waitForLockWaiters(1, on: app.db)
                return attempt
            }
            #expect(try await attempt.value == .conflict)
            let signIns = try await ServiceAccountSignIn.of([accountID], on: app.db)
            #expect(signIns.map(\.identity) == ["spiffe://strato.local/ops/robot"])
        }
    }

    @Test("A sign-in that was added after the preview keeps the account from becoming system admin")
    func addedAfterPreview() async throws {
        try await withFixture { fixture in
            let seen = try await fixture.signIns()
            let added = try await fixture.app.send(
                .POST, "\(fixture.accountPath)/oidc-trusts", json: Self.trust, token: fixture.olga)
            #expect(added.status == .created, "\(added.body.string)")

            for confirmed in [seen, []] {
                let refused = try await fixture.app.send(
                    .POST, "/api/policies",
                    json: fixture.policy(
                        for: "service_account", fixture.account.requireID(), ["confirmedSignIns": confirmed]),
                    token: fixture.root)
                #expect(refused.status == .conflict, "\(refused.body.string)")
                #expect(refused.body.string.contains("signs in as 'robot'"), "\(refused.body.string)")
            }
            #expect(try await !fixture.isSystemAdmin())

            // Once it is system admin, an edit has nothing new to confirm.
            let policy = try await fixture.makeSystemAdmin()
            let edit = try await fixture.app.send(
                .PATCH, "/api/policies/\(policy.id)", json: ["revision": policy.revision, "description": "Runs it"],
                token: fixture.root)
            #expect(edit.status == .ok, "\(edit.body.string)")
        }
    }

    @Test("Renewing an ended policy waits for a change of the account and refuses a sign-in it added")
    func renewed() async throws {
        try await withFixture { fixture in
            let app = fixture.app
            let policy = try await fixture.makeSystemAdmin()
            let ended = Date().addingTimeInterval(-60)
            try await AccessPolicy.query(on: app.db).filter(\.$id == policy.id).set(\.$endsAt, to: ended).update()
            try await RoleBinding.query(on: app.db).filter(\.$policyID == policy.id)
                .set(\.$expiresAt, to: ended).update()
            #expect(try await !fixture.isSystemAdmin())

            let accountID = try fixture.account.requireID()
            // An edit that leaves it ended makes nobody system admin.
            let edit = try await app.send(
                .PATCH, "/api/policies/\(policy.id)", json: ["revision": policy.revision, "description": "Ran it"],
                token: fixture.root)
            #expect(edit.status == .ok, "\(edit.body.string)")
            let revision = try edit.content.decode(AccessPolicyController.Policy.self).revision
            let renew = { @Sendable (signIns: [String]) in
                try await app.send(
                    .PATCH, "/api/policies/\(policy.id)",
                    json: ["revision": revision, "until": NSNull(), "confirmedSignIns": signIns],
                    token: fixture.root)
            }
            let seen = try await fixture.signIns()
            // As a change by the project's admin does it, still uncommitted.
            let renewal = try await app.db.transaction { db in
                try await AuthorizedAccountChange.none.confirm([accountID], on: db)
                let renewal = Task { try await renew(seen) }
                try await waitForLockWaiters(1, on: app.db)
                try await WorkloadRegistration(
                    spiffeID: "spiffe://strato.local/ops/olga", kind: .serviceAccount, serviceAccountID: accountID
                ).save(on: db)
                return renewal
            }
            let refused = try await renewal.value
            #expect(refused.status == .conflict, "\(refused.body.string)")
            #expect(refused.body.string.contains("olga' signs in as 'robot'"), "\(refused.body.string)")
            #expect(try await !fixture.isSystemAdmin())

            let response = try await renew(fixture.signIns())
            #expect(response.status == .ok, "\(response.body.string)")
            #expect(try await fixture.isSystemAdmin())
            let grants = try await AuditEvent.query(on: app.db)
                .filter(\.$eventType == "iam.platform_admin_granted").count()
            #expect(grants == 2)
        }
    }

    @Test("It doesn't count as the last system admin")
    func neverTheLast() async throws {
        try await withFixture { fixture in
            try await fixture.makeSystemAdmin()
            let policy = try #require(
                try await AccessPolicy.query(on: fixture.app.db).filter(\.$name == "root-system-admin").first())
            for token in [fixture.root, fixture.robot] {
                let refused = try await fixture.app.send(
                    .DELETE, "/api/policies/\(policy.requireID())", token: token)
                #expect(refused.status == .conflict, "\(refused.body.string)")
            }
            let handover = try await fixture.app.send(
                .PATCH, "/api/policies/\(policy.requireID())",
                json: [
                    "revision": policy.revision,
                    "who": [["type": "service_account", "id": fixture.account.requireID().uuidString]],
                    "confirmedSignIns": fixture.signIns(),
                ], token: fixture.root)
            #expect(handover.status == .conflict, "\(handover.body.string)")
            #expect(handover.body.string.contains("no system admin left"), "\(handover.body.string)")
        }
    }

    @Test(
        "No other machine can be system admin",
        arguments: ["virtual_machine", "sandbox", "workload"])
    func otherMachines(_ type: String) async throws {
        try await withFixture { fixture in
            let id: UUID
            switch type {
            case "virtual_machine":
                id = try await fixture.builder.createVM(name: "vm", project: fixture.project).requireID()
            case "sandbox":
                id = try await fixture.builder.createSandbox(name: "box", project: fixture.project).requireID()
            default:
                let registration = WorkloadRegistration(
                    spiffeID: "spiffe://strato.local/ops/job", kind: .workload,
                    organizationID: try fixture.organization.requireID())
                try await registration.save(on: fixture.app.db)
                id = try registration.requireID()
            }
            let refused = try await fixture.app.send(
                .POST, "/api/policies", json: fixture.policy(for: type, id), token: fixture.root)
            #expect(refused.status == .badRequest, "\(refused.body.string)")
        }
    }

    @Test("An organization's admin can't make their service account system admin")
    func onlySystemAdminsGiveIt() async throws {
        try await withFixture { fixture in
            let refused = try await fixture.app.send(
                .POST, "/api/policies", json: fixture.policy(for: "service_account", fixture.account.requireID()),
                token: fixture.olga)
            #expect(refused.status == .forbidden, "\(refused.body.string)")
            #expect(try await !fixture.isSystemAdmin())
        }
    }
}
