import AppTestSupport
import Crypto
import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// What a service account may do through the API is up to its roles (#2001).
/// Only what is about a person is closed to it.
@Suite("Machine API Access", .serialized, .postgresFixture)
struct MachineAPIAccessTests {
    private struct Machine {
        let id: UUID
        let token: String
    }

    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let organization: Organization
        let project: Project
        let signer: TestJWTSVIDSigner

        func machine(
            _ name: String, role: IAMRole?, on node: IAMNode? = nil, outsideToken: Bool = false
        ) async throws -> Machine {
            let account = ServiceAccount(name: name, projectID: try project.requireID())
            try await account.save(on: app.db)
            let id = try account.requireID()
            try await WorkloadRegistration(
                spiffeID: "spiffe://strato.local/ci/\(name)", kind: .serviceAccount, serviceAccountID: id
            ).save(on: app.db)
            if let role {
                let node = try node ?? IAMNode(type: .project, id: project.requireID())
                try await RoleBinding(
                    principalType: .serviceAccount, principalID: id, role: role, nodeType: node.type, nodeID: node.id
                ).save(on: app.db)
            }
            let token: String
            if outsideToken {
                let trust = ServiceAccountOIDCTrust()
                trust.$serviceAccount.id = id
                trust.name = "ci"
                trust.issuer = "https://issuer.example"
                trust.audience = "https://strato.example"
                trust.subject = "repo:example/\(name):ref:refs/heads/main"
                trust.claims = [:]
                trust.createdBy = "user:test"
                try await trust.save(on: app.db)
                token = ServiceAccountAccessToken.generate()
                try await ServiceAccountAccessToken(
                    serviceAccountID: id, trustID: try trust.requireID(),
                    tokenHash: ServiceAccountAccessToken.hash(token),
                    expiresAt: Date().addingTimeInterval(ServiceAccountAccessToken.lifetime)
                ).save(on: app.db)
            } else {
                token = try await signer.sign(
                    subject: "spiffe://strato.local/ci/\(name)", audience: ["spiffe://strato.local/control-plane"])
            }
            return Machine(id: id, token: token)
        }

        func send(
            _ method: HTTPMethod, _ path: String, as machine: Machine, json: String? = nil
        ) async throws -> (status: HTTPStatus, body: String) {
            var answer: (HTTPStatus, String) = (.internalServerError, "")
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: machine.token)
                if let json {
                    req.headers.contentType = .json
                    req.body = ByteBuffer(string: json)
                }
            } afterResponse: { response in
                answer = (response.status, response.body.string)
            }
            return answer
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withProjectApp(prefix: "machine-api") { app, builder, project in
            app.logger.logLevel = .error
            let signer = try TestJWTSVIDSigner()
            app.jwtSVIDAuthorityStore = JWTSVIDAuthorityStore(
                source: MutableJWTAuthoritySource(trustDomain: "strato.local", jwks: signer.jwks),
                audience: "spiffe://strato.local/control-plane", logger: app.logger)
            try await test(
                Fixture(
                    app: app, builder: builder, organization: project.organization, project: project.project,
                    signer: signer))
        }
    }

    private struct Created: Decodable {
        struct Resource: Decodable { let id: UUID }
        let id: UUID?
        let resource: Resource?
        let operationId: UUID?
    }

    @Test("An outside-issued service token stops at expiry and when its trust or account is deleted")
    func outsideTokenLifetime() async throws {
        try await withFixture { fixture in
            let machine = try await fixture.machine("temporary", role: .viewer, outsideToken: true)
            let path = "/api/projects"
            #expect(try await fixture.send(.GET, path, as: machine).status == .ok)

            let row = try #require(try await ServiceAccountAccessToken.query(on: fixture.app.db).first())
            let tooLong = ServiceAccountAccessToken(
                serviceAccountID: machine.id, trustID: row.$trust.id,
                tokenHash: ServiceAccountAccessToken.hash(ServiceAccountAccessToken.generate()),
                expiresAt: Date().addingTimeInterval(7200))
            await #expect(throws: (any Error).self) { try await tooLong.save(on: fixture.app.db) }
            let signIn = RequestSignIn(
                principalType: .serviceAccount, principalID: machine.id, sessionEpoch: nil,
                source: .serviceAccountToken(id: try row.requireID()))
            let node = IAMNode(type: .project, id: try fixture.project.requireID())
            #expect(try await signIn.allows("project:read", on: node, path: path, app: fixture.app))
            let past = Date().addingTimeInterval(-7200)
            row.createdAt = past
            row.expiresAt = past.addingTimeInterval(120)
            try await row.save(on: fixture.app.db)
            #expect(try await fixture.send(.GET, path, as: machine).status == .unauthorized)
            #expect(try await !signIn.allows("project:read", on: node, path: path, app: fixture.app))

            row.createdAt = Date()
            row.expiresAt = row.createdAt!.addingTimeInterval(120)
            try await row.save(on: fixture.app.db)
            #expect(try await fixture.send(.GET, path, as: machine).status == .ok)
            try await ServiceAccountOIDCTrust.query(on: fixture.app.db)
                .filter(\.$id == row.$trust.id).delete()
            #expect(try await fixture.send(.GET, path, as: machine).status == .unauthorized)
            #expect(try await !signIn.allows("project:read", on: node, path: path, app: fixture.app))
            #expect(try await ServiceAccountAccessToken.query(on: fixture.app.db).count() == 0)

            let second = try await fixture.machine("deleted-account", role: .viewer, outsideToken: true)
            #expect(try await fixture.send(.GET, path, as: second).status == .ok)
            let anotherTrust = try #require(try await ServiceAccountAccessToken.query(on: fixture.app.db).first())
            let mismatched = ServiceAccountAccessToken(
                serviceAccountID: machine.id, trustID: anotherTrust.$trust.id,
                tokenHash: ServiceAccountAccessToken.hash(ServiceAccountAccessToken.generate()),
                expiresAt: Date().addingTimeInterval(120))
            await #expect(throws: (any Error).self) { try await mismatched.save(on: fixture.app.db) }
            try await ServiceAccount.query(on: fixture.app.db).filter(\.$id == second.id).delete()
            #expect(try await fixture.send(.GET, path, as: second).status == .unauthorized)
        }
    }

    @Test("A key-bound service token is refused without its DPoP proof")
    func outsideTokenRequiresKey() async throws {
        try await withFixture { fixture in
            let machine = try await fixture.machine("key-bound", role: .viewer, outsideToken: true)
            let holder = KeyHolder()
            let publicKey = holder.key.publicKey.rawRepresentation
            let row = try #require(try await ServiceAccountAccessToken.query(on: fixture.app.db).first())
            row.dpopKeyThumbprint = DPoPProof.thumbprint(
                x: Data(publicKey.prefix(32)), y: Data(publicKey.suffix(32)))
            row.dpopServer = holder.origin
            try await row.save(on: fixture.app.db)
            #expect(try await fixture.send(.GET, "/api/projects", as: machine).status == .unauthorized)

            var status = HTTPStatus.internalServerError
            try await fixture.app.test(.GET, "/api/projects") { request in
                request.headers.replaceOrAdd(name: "Authorization", value: "DPoP \(machine.token)")
                request.headers.replaceOrAdd(
                    name: "DPoP", value: try holder.proof(.GET, "/api/projects", token: machine.token))
            } afterResponse: { response in
                status = response.status
            }
            #expect(status == .ok)
        }
    }

    @Test("Audit attribution names the service account and the outside trust")
    func outsideTokenAudit() async throws {
        try await withFixture { fixture in
            fixture.app.testOnlyLoginRoutePrefixes = ["/test-machine-audit"]
            fixture.app.get("test-machine-audit") { request async -> [String: String] in
                var metadata = await request.auditActorMetadata()
                metadata["username"] = request.auditUsername
                metadata["principal"] = request.actingPrincipal?.subject
                metadata["hasSignIn"] = request.signIn == nil ? "false" : "true"
                return metadata
            }
            let machine = try await fixture.machine("audited", role: .viewer, outsideToken: true)
            let answer = try await fixture.send(.GET, "/test-machine-audit", as: machine)
            #expect(answer.status == .ok)
            let metadata = try JSONDecoder().decode([String: String].self, from: Data(answer.body.utf8))
            #expect(metadata["actorType"] == "service_account")
            #expect(metadata["actorId"] == machine.id.uuidString)
            #expect(metadata["actorName"] == "audited")
            #expect(metadata["actorIssuer"] == "https://issuer.example")
            #expect(metadata["actorSubject"] == "repo:example/audited:ref:refs/heads/main")
            #expect(metadata["username"] == metadata["actorSubject"])
            #expect(metadata["actorTrustId"] != nil)
            #expect(metadata["hasSignIn"] == "true")
        }
    }

    @Test("Changing a trust keeps the target and the outside actor distinct in audit")
    func outsideTokenTrustAudit() async throws {
        try await withFixture { fixture in
            // Another suite allows only its own issuer, for the whole process.
            fixture.app.controlPlaneConfiguration = try await ControlPlaneConfiguration.load(
                environmentVariables: ProcessInfo.processInfo.environment.merging([
                    "OIDC_DISCOVERY_ALLOWED_HOSTS": "token.actions.githubusercontent.com"
                ]) { $1 }, for: .testing)
            let machine = try await fixture.machine("policy-writer", role: .admin, outsideToken: true)
            let response = try await fixture.send(
                .POST, "/api/service-accounts/\(machine.id)/oidc-trusts", as: machine,
                json: """
                    {"name":"target","issuer":"https://token.actions.githubusercontent.com",\
                    "subject":"repo:owner@1/repo@2:ref:refs/heads/main",\
                    "claims":{"repository_id":"2"}}
                    """)
            #expect(response.status == .created)
            let event = try #require(
                try await AuditEvent.query(on: fixture.app.db)
                    .filter(\.$eventType == AuditEventType.oidcTrustCreated.rawValue).first())
            #expect(event.metadata?["issuer"] == "https://token.actions.githubusercontent.com")
            #expect(event.metadata?["subject"] == "repo:owner@1/repo@2:ref:refs/heads/main")
            #expect(event.metadata?["actorIssuer"] == "https://issuer.example")
            #expect(event.metadata?["actorSubject"] == "repo:example/policy-writer:ref:refs/heads/main")
            #expect(event.metadata?["actorTrustId"] != nil)
        }
    }

    @Test("A machine may label what it creates with the labels that its groups have")
    func ownLabels() async throws {
        try await withFixture { fixture in
            let deployer = try await fixture.machine("deployer", role: .editor)
            let group = App.Group(
                name: "Payments", description: "", organizationID: try fixture.organization.requireID())
            group.labels = ["team": "payments"]
            try await group.save(on: fixture.app.db)
            func create(team: String) async throws -> (status: HTTPStatus, body: String) {
                try await fixture.send(
                    .POST, "/api/volumes", as: deployer,
                    json: """
                        {"name":"data","projectId":"\(try fixture.project.requireID())","sizeGB":1,
                         "labels":{"team":"\(team)"}}
                        """)
            }
            #expect(try await create(team: "payments").status == .forbidden)
            try await #require(
                GroupMachine(IAMPrincipal(type: .serviceAccount, id: deployer.id), groupID: group.requireID())
            ).save(on: fixture.app.db)
            #expect(try await create(team: "search").status == .forbidden)
            #expect(try await Volume.query(on: fixture.app.db).count() == 0)
            let created = try await create(team: "payments")
            #expect([.ok, .accepted].contains(created.status), "\(created.body)")
            #expect(try await Volume.query(on: fixture.app.db).first()?.labels == ["team": "payments"])
        }
    }

    @Test("An editor creates, lists, changes and deletes each kind of project resource, and a viewer only lists")
    func projectResources() async throws {
        try await withFixture { fixture in
            let projectID = try fixture.project.requireID()
            let site = try await fixture.builder.createSite(
                name: "machine-site", organizationScope: .organization(try fixture.organization.requireID()))
            let network = try await fixture.builder.createNetwork(
                name: "existing", project: fixture.project, subnet: "10.90.0.0/24")
            let editor = try await fixture.machine("editor", role: .editor)
            let viewer = try await fixture.machine("viewer", role: .viewer)
            let nobody = try await fixture.machine("nobody", role: nil)

            // Path, how to create one, how to change it.
            let kinds: [(path: String, create: String, change: String?)] = [
                (
                    "/api/sandboxes",
                    #"{"name":"made","image":"ghcr.io/acme/worker:v1","projectId":"\#(projectID)"}"#,
                    #"{"name":"changed"}"#
                ),
                (
                    "/api/volumes", #"{"name":"made","projectId":"\#(projectID)","sizeGB":1}"#,
                    #"{"name":"changed"}"#
                ),
                (
                    "/api/networks",
                    #"{"name":"made","subnet":"10.91.0.0/24","projectId":"\#(projectID)","siteId":"\#(try site.requireID())"}"#,
                    #"{"name":"changed"}"#
                ),
                (
                    "/api/security-groups", #"{"name":"made","projectId":"\#(projectID)"}"#, #"{"name":"changed"}"#
                ),
                (
                    "/api/dns-zones", #"{"name":"made.internal","projectId":"\#(projectID)"}"#,
                    #"{"description":"changed"}"#
                ),
                (
                    "/api/load-balancers",
                    #"{"name":"made","projectId":"\#(projectID)","logicalNetworkId":"\#(try network.requireID())","protocol":"tcp"}"#,
                    #"{"name":"changed"}"#
                ),
            ]
            for kind in kinds {
                for refused in [viewer, nobody] {
                    let answer = try await fixture.send(.POST, kind.path, as: refused, json: kind.create)
                    #expect(answer.status == .forbidden, "\(kind.path): \(answer)")
                }
                let made = try await fixture.send(.POST, kind.path, as: editor, json: kind.create)
                #expect((200..<300).contains(made.status.code), "\(kind.path): \(made)")
                let created = try JSONDecoder().decode(Created.self, from: Data(made.body.utf8))
                let id = try #require(created.resource?.id ?? created.id, "\(kind.path): \(made.body)")

                for (reader, sees) in [(editor, true), (viewer, true), (nobody, false)] {
                    let list = try await fixture.send(.GET, kind.path, as: reader)
                    #expect(list.status == .ok, "\(kind.path): \(list)")
                    #expect(list.body.lowercased().contains(id.uuidString.lowercased()) == sees, "\(kind.path)")
                }
                if let change = kind.change {
                    #expect(
                        try await fixture.send(.PUT, "\(kind.path)/\(id)", as: viewer, json: change).status
                            == .forbidden, "\(kind.path)")
                    let changed = try await fixture.send(.PUT, "\(kind.path)/\(id)", as: editor, json: change)
                    #expect(changed.status.code < 300, "\(kind.path): \(changed)")
                }
                #expect(
                    try await fixture.send(.DELETE, "\(kind.path)/\(id)", as: viewer).status == .forbidden,
                    "\(kind.path)")
                let deleted = try await fixture.send(.DELETE, "\(kind.path)/\(id)", as: editor)
                #expect(deleted.status.code < 300 || deleted.status == .conflict, "\(kind.path): \(deleted)")
            }
        }
    }

    @Test("A service account follows the operations it started, also after its role is gone")
    func followsItsOperations() async throws {
        try await withFixture { fixture in
            let editor = try await fixture.machine("starter", role: .editor)
            let other = try await fixture.machine("bystander", role: nil)
            let sandbox = try await fixture.builder.createSandbox(name: "short-lived", project: fixture.project)
            let sandboxID = try sandbox.requireID()

            let deleted = try await fixture.send(.DELETE, "/api/sandboxes/\(sandboxID)", as: editor)
            #expect(deleted.status.code < 300, "\(deleted)")
            let event = try #require(
                try await ResourceEvent.query(on: fixture.app.db)
                    .filter(\.$resourceID == sandboxID).filter(\.$phase == .requested).first())
            #expect(event.actor == .serviceAccount(editor.id))

            // Nothing of the sandbox is left to read, only who started the delete.
            try await Sandbox.query(on: fixture.app.db).filter(\.$id == sandboxID).delete()
            try await RoleBinding.query(on: fixture.app.db).filter(\.$principalID == editor.id).delete()
            let operation = "/api/operations/\(try event.requireID())"
            #expect(try await fixture.send(.GET, operation, as: editor).status == .ok)
            #expect(try await fixture.send(.GET, operation, as: other).status == .notFound)
        }
    }

    @Test("Lists show a service account the projects and organizations it has a role on")
    func listsFollowRoles() async throws {
        try await withFixture { fixture in
            let organizationID = try fixture.organization.requireID()
            let elsewhere = try await fixture.builder.createOrganization(name: "Elsewhere")
            let foreign = try await fixture.builder.createProject(
                name: "Foreign", description: "d", organization: elsewhere)
            let onProject = try await fixture.machine("on-project", role: .viewer)
            let onOrganization = try await fixture.machine(
                "on-organization", role: .viewer, on: IAMNode(type: .organization, id: organizationID))

            for machine in [onProject, onOrganization] {
                let projects = try await fixture.send(.GET, "/api/projects", as: machine)
                #expect(projects.status == .ok)
                #expect(projects.body.contains(try fixture.project.requireID().uuidString))
                #expect(!projects.body.contains(try foreign.requireID().uuidString))
            }
            #expect(try await fixture.send(.GET, "/api/organizations", as: onProject).body == "[]")
            let organizations = try await fixture.send(.GET, "/api/organizations", as: onOrganization)
            #expect(organizations.body.contains(organizationID.uuidString))
            #expect(!organizations.body.contains(try elsewhere.requireID().uuidString))
        }
    }

    @Test("A project that a service account creates has that account as its admin")
    func createsProject() async throws {
        try await withFixture { fixture in
            let organizationID = try fixture.organization.requireID()
            let creator = try await fixture.machine(
                "project-maker", role: .admin, on: IAMNode(type: .organization, id: organizationID))
            let made = try await fixture.send(
                .POST, "/api/organizations/\(organizationID)/projects", as: creator,
                json: #"{"name":"by-ci","description":"d"}"#)
            #expect(made.status.code < 300, "\(made)")
            let project = try #require(
                try await Project.query(on: fixture.app.db).filter(\.$name == "by-ci").first())
            let binding = try #require(
                try await RoleBinding.query(on: fixture.app.db).filter(\.$nodeID == project.requireID()).first())
            #expect(binding.principalType == IAMPrincipalType.serviceAccount.rawValue)
            #expect(binding.principalID == creator.id)
            #expect(binding.roleID == IAMRole.admin.seededID)
        }
    }

    @Test("An operator machine gets as far as the guest when it runs a command, a viewer doesn't")
    func runsCommands() async throws {
        try await withFixture { fixture in
            let builder = fixture.builder
            let db = fixture.app.db
            // Placed and running, but without a live connection to the host in
            // this replica: a request that passes every check ends in a 503.
            let agentID = try await builder.registerAgent(
                on: fixture.app, named: "machine-exec", hostname: "test-host",
                hypervisors: [
                    HypervisorSupport(
                        type: .qemu, available: true, accelerated: true, supportsVsock: true, supportsGuestExec: true)
                ],
                sandboxCapable: true)
            let vm = try await builder.createVM(name: "target", project: fixture.project)
            let now = try await ClusterClock.read(on: db)
            vm.guestAgentEnabled = true
            vm.hypervisorId = agentID
            vm.setStatus(.running, at: now)
            try await vm.save(on: db)
            let sandbox = try await builder.createSandbox(name: "target", project: fixture.project)
            sandbox.hypervisorId = agentID
            sandbox.setStatus(.running, at: now)
            try await sandbox.save(on: db)

            let `operator` = try await fixture.machine("operator", role: .operator)
            // Commands in VMs are in no default role, for machines as for people.
            let vmPath = "/api/vms/\(try vm.requireID())/exec"
            let body = #"{"command":["/usr/bin/id"]}"#
            #expect(try await fixture.send(.POST, vmPath, as: `operator`, json: body).status == .forbidden)
            try await saveAllow(
                ["vm:exec"], to: .serviceAccount(`operator`.id),
                at: IAMNode(type: .virtualMachine, id: vm.requireID()), on: db)
            let viewer = try await fixture.machine("onlooker", role: .viewer)
            for path in [vmPath, "/api/sandboxes/\(try sandbox.requireID())/exec"] {
                #expect(try await fixture.send(.POST, path, as: viewer, json: body).status == .forbidden, "\(path)")
                let answer = try await fixture.send(.POST, path, as: `operator`, json: body)
                #expect(answer.status == .serviceUnavailable, "\(path): \(answer)")
            }
        }
    }

    @Test("A VM's open sessions name the machine that opened them")
    func sessionsNameTheMachine() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            let account = try await fixture.machine("shell", role: .operator)
            let vmID = try await fixture.builder.createVM(name: "watched", project: fixture.project).requireID()
            let sessionID = UUID()
            try await VMExecSessionLimits.reserve(
                id: sessionID, vmID: vmID, caller: .serviceAccount(account.id), username: "shell", on: db)
            try await VMExecSessionLimits.attach(id: sessionID, on: db)

            let session = try #require(try await VMExecSessionLimits.list(vmID: vmID, on: db).first)
            #expect(session.actorType == .serviceAccount)
            #expect(session.actorId == account.id)
            #expect(session.userId == nil)
            #expect(session.username == "shell")
        }
    }

    @Test("A fleet run belongs to the machine that prepared it")
    func fleetRuns() async throws {
        try await withFixture { fixture in
            let vm = try await fixture.builder.createVM(name: "fleet", project: fixture.project)
            let owner = try await fixture.machine("fleet-owner", role: .operator)
            let other = try await fixture.machine("fleet-other", role: .admin)
            let selector = "project=\(try fixture.project.requireID())"
            let prepared = try await fixture.send(
                .POST, "/api/vm-fleet-runs", as: owner,
                json: #"{"selector":"\#(selector)","command":["/usr/bin/id"]}"#)
            #expect(prepared.status == .ok, "\(prepared)")
            #expect(prepared.body.contains(try vm.requireID().uuidString))

            let run = try #require(try await VMFleetRun.query(on: fixture.app.db).first())
            #expect(run.actorType == .serviceAccount)
            #expect(run.actorID == owner.id)
            let path = "/api/vm-fleet-runs/\(try run.requireID())"
            #expect(try await fixture.send(.GET, path, as: owner).status == .ok)
            #expect(try await fixture.send(.GET, path, as: other).status == .notFound)
        }
    }

    /// Routes about a person, by who that person is.
    private static let personOnly: Set<String> = [
        // Whose first member and admin the caller becomes.
        "POST /api/organizations",
        // Whose browser opens it next.
        "POST /api/organizations/:organizationID/switch",
        // Who sent the invitation.
        "POST /api/organizations/:organizationID/members",
        // Who was invited.
        "GET /api/organizations/invitations",
        "POST /api/organizations/:organizationID/invitations/:invitationID/accept",
        // Who answers for the credential.
        "POST /organizations/:organizationID/settings/scim-tokens",
    ]

    /// Walks the whole API, so a new route that asks for a person has to be
    /// listed above with a reason.
    @Test(
        "No route refuses an admin machine for being a machine, except the ones about a person",
        arguments: [false, true])
    func everyRoute(outsideToken: Bool) async throws {
        try await withFixture { fixture in
            let organizationID = try fixture.organization.requireID()
            let builder = fixture.builder
            let machine = try await fixture.machine(
                "walker", role: .admin, on: IAMNode(type: .organization, id: organizationID),
                outsideToken: outsideToken)
            let nobody = try await fixture.machine("walker-without-role", role: nil, outsideToken: outsideToken)
            let known: [String: UUID] = [
                "organizationID": organizationID,
                "projectID": try fixture.project.requireID(),
                "vmID": try await builder.createVM(name: "walked", project: fixture.project).requireID(),
                "imageID": try await builder.createImage(
                    project: fixture.project,
                    uploadedBy: builder.createUser(username: "walk", email: "walk@example.com")
                ).requireID(),
                "sandboxID": try await builder.createSandbox(name: "walked", project: fixture.project).requireID(),
                "ouID": try await builder.createOU(
                    name: "Walked", description: "d", organization: fixture.organization
                ).requireID(),
            ]

            var refused: Set<String> = []
            var personOnlyPrefix: Set<String> = []
            // Deletes come last and deepest first, so that they don't take the
            // fixture away from the other routes. The project goes at the very
            // end, and the machine with it.
            func order(_ route: Route) -> (Int, Int, String) {
                guard route.method == .DELETE else { return (0, 0, "") }
                return (1, -route.path.count, route.path.map(\.description).joined(separator: "/"))
            }
            for route in fixture.app.routes.all.sorted(by: { order($0) < order($1) }) {
                let pattern = "/" + route.path.map(\.description).joined(separator: "/")
                let key = "\(route.method.rawValue) \(pattern)"
                let routeClass = AuthorizationMiddleware.classify(path: pattern)
                guard routeClass != .isPublic else { continue }
                let path =
                    "/"
                    + route.path.map { component -> String in
                        guard case .parameter(let name) = component else { return component.description }
                        return (known[name] ?? UUID()).uuidString
                    }.joined(separator: "/")

                // Without a role, nothing changes and nothing leaks.
                let without = try await fixture.send(route.method, path, as: nobody)
                if route.method != .GET, routeClass == .handlerChecked {
                    #expect(without.status.code >= 400, "\(key) served a machine without a role: \(without.status)")
                }
                let answer = try await fixture.send(route.method, path, as: machine)
                #expect(answer.status != .unauthorized, "\(key)")
                #expect(answer.status != .internalServerError, "\(key): \(answer.body)")
                if answer.body.contains("only available to user principals") {
                    if routeClass == .personOnly { personOnlyPrefix.insert(key) } else { refused.insert(key) }
                }
            }
            #expect(refused == Self.personOnly)
            #expect(!personOnlyPrefix.isEmpty)
        }
    }
}
