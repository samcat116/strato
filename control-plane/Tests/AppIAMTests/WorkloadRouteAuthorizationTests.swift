import AppTestSupport
import Fluent
import Testing
import Vapor
import VaporTesting

@testable import App

/// The handler holds the only check of a VM or sandbox route (#1999). These
/// walk every such route, so a new one without a check, or with a weaker one
/// than its neighbors, fails here.
@Suite("Workload Route Authorization", .serialized, .postgresFixture)
struct WorkloadRouteAuthorizationTests {
    /// What a route on one VM or sandbox asks for.
    private struct Check: Equatable {
        /// Refused to someone with no role at all.
        let first: String
        /// Refused to a viewer of the project, or nil if viewing is enough.
        let viewer: String?

        static func read(_ kind: String) -> Check { Check(first: "\(kind):read", viewer: nil) }
        static func only(_ action: String) -> Check { Check(first: action, viewer: action) }
        /// Routes on a snapshot: seeing the guest, then acting on the snapshot.
        static func snapshot(_ kind: String, _ action: String) -> Check {
            Check(first: "\(kind):read", viewer: "\(kind):\(action)")
        }
    }

    private static let checks: [String: Check] = {
        let vm = "/api/vms/:vmID"
        let sandbox = "/api/sandboxes/:sandboxID"
        return [
            "GET \(vm)": .read("vm"),
            "PUT \(vm)": .only("vm:update"),
            "PATCH \(vm)": .only("vm:update"),
            "DELETE \(vm)": .only("vm:delete"),
            "GET \(vm)/project-grant": .read("vm"),
            "GET \(vm)/guest-config": .only("vm:configureGuest"),
            "PUT \(vm)/guest-config": .only("vm:configureGuest"),
            "PUT \(vm)/certificate-issuance": .only("vm:update"),
            "GET \(vm)/buckets": .read("vm"),
            "PUT \(vm)/buckets/:bucketId": .only("vm:update"),
            "DELETE \(vm)/buckets/:bucketId": .only("vm:update"),
            "POST \(vm)/start": .only("vm:start"),
            "POST \(vm)/retry-placement": .only("vm:start"),
            "POST \(vm)/stop": .only("vm:stop"),
            "POST \(vm)/restart": .only("vm:restart"),
            "POST \(vm)/pause": .only("vm:pause"),
            "POST \(vm)/resume": .only("vm:resume"),
            "POST \(vm)/migrate": .only("vm:migrate"),
            "GET \(vm)/migrations": .read("vm"),
            "GET \(vm)/migrations/:migrationID": .read("vm"),
            "POST \(vm)/migrations/:migrationID/cancel": .only("vm:migrate"),
            "GET \(vm)/status": .read("vm"),
            "GET \(vm)/operations": .read("vm"),
            "GET \(vm)/logs": .read("vm"),
            "POST \(vm)/exec": .only("vm:exec"),
            "GET \(vm)/exec/:sessionID/attach": .only("vm:exec"),
            "GET \(vm)/exec-sessions": .read("vm"),
            "POST \(vm)/exec-sessions/:sessionID/terminate": .only("vm:exec"),
            "POST \(vm)/actions/run": .only("vm:runCommand"),
            "GET \(vm)/console": .only("vm:viewConsole"),
            "POST \(vm)/console/vnc": .only("vm:viewConsole"),
            "GET \(vm)/console/vnc/:sessionID/attach": .only("vm:viewConsole"),
            "GET \(vm)/interfaces": .read("vm"),
            "POST \(vm)/interfaces": .only("vm:update"),
            "DELETE \(vm)/interfaces/:interfaceID": .only("vm:update"),
            "POST \(vm)/interfaces/:interfaceID/retry": .only("vm:update"),
            "GET \(vm)/snapshots": .read("vm"),
            "POST \(vm)/snapshots": .only("vm:snapshot"),
            "PUT \(vm)/snapshots/:snapshotID": .snapshot("vm", "snapshot"),
            "DELETE \(vm)/snapshots/:snapshotID": .snapshot("vm", "snapshot"),
            "POST \(vm)/snapshots/:snapshotID/restore": .only("vm:restore"),

            "GET \(sandbox)": .read("sandbox"),
            "PUT \(sandbox)": .only("sandbox:update"),
            "DELETE \(sandbox)": .only("sandbox:delete"),
            "PUT \(sandbox)/certificate-issuance": .only("sandbox:update"),
            "POST \(sandbox)/start": .only("sandbox:start"),
            "POST \(sandbox)/stop": .only("sandbox:stop"),
            "POST \(sandbox)/restart": .only("sandbox:restart"),
            "GET \(sandbox)/status": .read("sandbox"),
            "GET \(sandbox)/operations": .read("sandbox"),
            "GET \(sandbox)/logs": .read("sandbox"),
            "POST \(sandbox)/exec": .only("sandbox:exec"),
            "POST \(sandbox)/exec/run": .only("sandbox:exec"),
            "GET \(sandbox)/exec/:sessionID/attach": .only("sandbox:exec"),
            "PUT \(sandbox)/files": .only("sandbox:exec"),
            "GET \(sandbox)/files": .only("sandbox:exec"),
            "GET \(sandbox)/ports/:port/connect": .only("sandbox:exec"),
            "POST \(sandbox)/ports/:port/preview": .only("sandbox:exec"),
            "GET \(sandbox)/snapshots": .read("sandbox"),
            "POST \(sandbox)/snapshots": .only("sandbox:snapshot"),
            "PUT \(sandbox)/snapshots/:snapshotID": .snapshot("sandbox", "snapshot"),
            "DELETE \(sandbox)/snapshots/:snapshotID": .snapshot("sandbox", "snapshot"),
            "POST \(sandbox)/snapshots/:snapshotID/restore": .only("sandbox:restore"),
            // The rest depends on the body, which names the project that gets the forks.
            "POST \(sandbox)/snapshots/:snapshotID/fork": .read("sandbox"),
            "POST \(sandbox)/snapshots/:snapshotID/export": .snapshot("sandbox", "export"),
        ]
    }()

    /// The routes on one VM or sandbox that sign-in protects. Lists and creates
    /// name no resource, and agents fetch snapshot artifacts with their own
    /// certificate.
    private func routes(of app: Application) -> [String: Route] {
        var routes: [String: Route] = [:]
        for route in app.routes.all {
            let path = "/" + route.path.map(\.description).joined(separator: "/")
            guard route.path.count > 2, path.hasPrefix("/api/vms/") || path.hasPrefix("/api/sandboxes/"),
                AuthorizationMiddleware.classify(path: path) != .isPublic
            else { continue }
            routes["\(route.method.rawValue) \(path)"] = route
        }
        return routes
    }

    @Test("Every route on a VM or sandbox asks for its permission before anything else")
    func everyRouteChecks() async throws {
        try await withProjectApp(prefix: "route-walk") { app, builder, fixture in
            let project = fixture.project
            let projectID = try project.requireID()
            let vm = try await builder.createVM(name: "walked-vm", project: project)
            let sandbox = try await builder.createSandbox(name: "walked-sandbox", project: project)
            let vmSnapshot = VMSnapshot(
                name: "walked", vmID: try vm.requireID(), projectID: projectID, environment: "development",
                agentId: nil, createdByID: nil)
            try await vmSnapshot.save(on: app.db)
            let sandboxSnapshot = SandboxSnapshot(
                name: "walked", sandboxID: try sandbox.requireID(), projectID: projectID,
                environment: "development", agentId: nil, createdByID: nil)
            try await sandboxSnapshot.save(on: app.db)

            let outsider = try await builder.createUser(username: "walk-out", email: "walk-out@example.com")
            let viewer = try await builder.createUser(username: "walk-view", email: "walk-view@example.com")
            try await RoleBindingService.grant(
                principalType: .user, principalID: viewer.requireID(), role: .viewer,
                nodeType: .project, nodeID: projectID, createdBy: nil, on: app.db)

            let routes = routes(of: app)
            #expect(Set(routes.keys) == Set(Self.checks.keys))
            app.iamDecisionLogConfig.recordDecisions = true

            for caller in [outsider, viewer] {
                let token = try await caller.generateAPIKey(on: app.db)
                let subject = try caller.requireID().uuidString
                for (key, route) in routes.sorted(by: { $0.key < $1.key }) {
                    let check = try #require(Self.checks[key])
                    let expected = caller === outsider ? check.first : check.viewer
                    let isVM = key.contains("/api/vms/")
                    let path =
                        "/"
                        + (try route.path.map { component -> String in
                            guard case .parameter(let name) = component else { return component.description }
                            switch name {
                            case "vmID": return try vm.requireID().uuidString
                            case "sandboxID": return try sandbox.requireID().uuidString
                            case "snapshotID":
                                return try (isVM ? vmSnapshot.requireID() : sandboxSnapshot.requireID()).uuidString
                            case "port": return "8080"
                            default: return UUID().uuidString
                            }
                        }).joined(separator: "/")

                    var status = HTTPStatus.ok
                    try await app.test(route.method, path) { req in
                        req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    } afterResponse: { response in
                        status = response.status
                    }
                    guard let expected else {
                        #expect(status != .forbidden, "\(key) refused a viewer")
                        continue
                    }
                    #expect(status == .forbidden, "\(key) answered \(caller.username) with \(status)")
                    let refused = try await refusedAction(path, method: route.method, subject: subject, on: app)
                    #expect(refused == expected, "\(key) asked \(caller.username) for \(refused ?? "nothing")")
                }
            }
        }
    }

    /// The action that the decision log says was refused.
    private func refusedAction(
        _ path: String, method: HTTPMethod, subject: String, on app: Application
    ) async throws -> String? {
        await app.iamDecisionRecorder.flush()
        return try await IAMDecisionLog.query(on: app.db)
            .filter(\.$path == path).filter(\.$method == method.rawValue)
            .filter(\.$subject == subject).filter(\.$decision == "deny").first()?.action
    }

    @Test("Restoring needs the permission on the VM or sandbox and on the snapshot")
    func restoreAsksForBoth() async throws {
        try await withProjectApp(prefix: "restore-both") { app, builder, fixture in
            let project = fixture.project
            let projectID = try project.requireID()
            let vmID = try await builder.createVM(name: "restored-vm", project: project).requireID()
            let sandboxID = try await builder.createSandbox(name: "restored-sandbox", project: project).requireID()
            let vmSnapshot = VMSnapshot(
                name: "one", vmID: vmID, projectID: projectID, environment: "production", agentId: nil,
                createdByID: nil)
            try await vmSnapshot.save(on: app.db)
            let sandboxSnapshot = SandboxSnapshot(
                name: "one", sandboxID: sandboxID, projectID: projectID, environment: "production", agentId: nil,
                createdByID: nil)
            try await sandboxSnapshot.save(on: app.db)
            let snapshots = [
                (IAMNodeType.vmSnapshot, try vmSnapshot.requireID(), "/api/vms/\(vmID)"),
                (IAMNodeType.sandboxSnapshot, try sandboxSnapshot.requireID(), "/api/sandboxes/\(sandboxID)"),
            ]

            // Sees the project, and may do everything with the snapshots alone.
            let narrow = try await builder.createUser(username: "narrow", email: "narrow@example.com")
            // The other way round. A snapshot belongs to the project, not to its machine.
            let machines = try await builder.createUser(username: "machines", email: "machines@example.com")
            let editor = try await builder.createUser(username: "restorer", email: "restorer@example.com")
            func grant(_ user: User, _ role: IAMRole, _ type: IAMNodeType, _ id: UUID) async throws {
                try await RoleBindingService.grant(
                    principalType: .user, principalID: user.requireID(), role: role, nodeType: type, nodeID: id,
                    createdBy: nil, on: app.db)
            }
            try await grant(narrow, .viewer, .project, projectID)
            for (type, id, _) in snapshots { try await grant(narrow, .admin, type, id) }
            try await grant(machines, .editor, .virtualMachine, vmID)
            try await grant(machines, .editor, .sandbox, sandboxID)
            try await grant(editor, .editor, .project, projectID)

            func restore(as user: User) async throws -> [HTTPStatus] {
                let token = try await user.generateAPIKey(on: app.db)
                var statuses: [HTTPStatus] = []
                for (_, id, path) in snapshots {
                    try await app.test(.POST, "\(path)/snapshots/\(id)/restore") { req in
                        req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    } afterResponse: {
                        statuses.append($0.status)
                    }
                }
                return statuses
            }
            #expect(try await restore(as: narrow) == [.forbidden, .forbidden])
            #expect(try await restore(as: machines) == [.forbidden, .forbidden])
            // Allowed, but these snapshots were never taken.
            #expect(try await restore(as: editor) == [.conflict, .conflict])

            _ = try await GuardrailStore.create(
                name: "keep-production", description: nil, effect: nil,
                node: IAMNode(type: .project, id: projectID), actions: ["vm:restore", "sandbox:restore"],
                principalMatch: .any, resourceMatch: .environment("production"), createdBy: nil, on: app.db)
            let version = try await PolicySetVersionService.current(on: app.db)
            await app.cedarPolicySet.rebuild(version: version, on: app.db)
            #expect(try await restore(as: editor) == [.forbidden, .forbidden])
        }
    }

    @Test("A refused console, display or shell is an ordinary 403, before any upgrade")
    func refusedBeforeUpgrade() async throws {
        try await withProjectApp(prefix: "ws-refusal", role: "viewer") { app, builder, fixture in
            let vm = try await builder.createVM(name: "no-shell", project: fixture.project).requireID()
            for path in ["console", "console/vnc/\(UUID())/attach", "exec/\(UUID())/attach"] {
                try await app.test(.GET, "/api/vms/\(vm)/\(path)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                    req.headers.replaceOrAdd(name: .upgrade, value: "websocket")
                } afterResponse: { response in
                    #expect(response.status == .forbidden)
                }
            }
        }
    }

    /// Agents use these links too, so the middleware lets everybody through and
    /// the handler has to ask who it is.
    @Test("A download link tells somebody without credentials nothing, not even that there is no such file")
    func downloadsAskWhoFirst() async throws {
        try await withProjectApp(prefix: "download-anonymous") { app, _, fixture in
            let project = try fixture.project.requireID()
            for path in [
                "/api/projects/\(project)/images/\(UUID())/download?artifact=disk-image",
                "/api/sandboxes/\(UUID())/snapshots/\(UUID())/artifacts/memory",
            ] {
                try await app.test(.GET, path) { response in
                    #expect(response.status == .unauthorized, "\(path)")
                }
            }
        }
    }
}
