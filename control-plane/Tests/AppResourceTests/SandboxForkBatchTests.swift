import AppTestSupport
import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// `POST /api/sandboxes/:id/snapshots/:snapshotId/fork` (STR-321): one
/// checkpoint into many sandboxes, each with its own environment variables.
@Suite("Sandbox fork batch", .serialized, .postgresFixture)
struct SandboxForkBatchTests {

    struct Body: Content {
        struct Fork: Content {
            var name: String?
            var env: [String: String]?
        }
        var count: Int?
        var forks: [Fork]?
        var name: String?
        var env: [String: String]?
        var ttlSeconds: Int?
        var environment: String?
        var securityGroupIds: [UUID]?
        var projectId: UUID?
    }

    private struct Fixture {
        let app: Application
        let organization: Organization
        let project: Project
        let source: Sandbox
        let snapshot: SandboxSnapshot
        let token: String

        /// Sends one fork request and returns its answer.
        func fork(_ body: Body, token: String? = nil, idempotencyKey: String? = nil) async throws
            -> TestingHTTPResponse
        {
            var response: TestingHTTPResponse?
            try await app.test(
                .POST, "/api/sandboxes/\(source.requireID())/snapshots/\(snapshot.requireID())/fork"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? self.token)
                if let idempotencyKey {
                    req.headers.replaceOrAdd(name: "Idempotency-Key", value: idempotencyKey)
                }
                try req.content.encode(body)
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        func storedForks() async throws -> [Sandbox] {
            try await Sandbox.query(on: app.db)
                .filter(\.$restoredFromSnapshotId == snapshot.requireID())
                .sort(\.$name).all()
        }
    }

    /// A ready checkpoint of a sandbox that has variables of its own and,
    /// with `networked`, a NIC on the project's network.
    private func withFixture(networked: Bool = false, _ test: (Fixture) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(username: "forker", email: "forker@example.com")
            let organization = try await builder.createOrganization(name: "Fork Org")
            try await builder.addUserToOrganization(user: user, organization: organization, role: "admin")
            user.currentOrganizationId = organization.id
            try await user.save(on: app.db)
            let project = try await builder.createProject(
                name: "Forks", description: "Fork batches", organization: organization)
            let agentID = try await builder.registerAgent(
                on: app, named: "fork-agent", hostname: "fork-host", architecture: .current,
                hypervisors: [
                    HypervisorSupport(
                        type: .firecracker, available: true, accelerated: true,
                        version: FirecrackerSnapshotFeatures.networkOverridesMinimumVersion)
                ],
                networkCapability: networked ? .overlay : nil,
                sandboxCapable: true, sandboxNetworkingCapable: networked)

            let source = try await builder.createSandbox(name: "prepared", project: project)
            source.env = ["SHARED": "source", "KEPT": "source"]
            source.hypervisorId = agentID
            try await source.save(on: app.db)
            if networked {
                let network = try await builder.createNetwork(name: "forks", project: project)
                try await SandboxNetworkInterface(
                    sandboxID: source.requireID(), logicalNetworkID: network.requireID(),
                    macAddress: "52:54:00:00:00:21"
                ).save(on: app.db)
            }

            let snapshot = SandboxSnapshot(
                name: "deps-installed", sandboxID: try source.requireID(), projectID: try project.requireID(),
                environment: source.environment, agentId: agentID, createdByID: try user.requireID())
            snapshot.status = .ready
            snapshot.architecture = CPUArchitecture.current.protocolValue
            snapshot.guestControlProtocolVersion = SandboxGuestControlProtocol.currentVersion
            snapshot.forkLayoutVersion = SandboxSnapshotForkLayout.currentVersion
            try await snapshot.save(on: app.db)

            try await test(
                Fixture(
                    app: app, organization: organization, project: project, source: source,
                    snapshot: snapshot, token: user.generateAPIKey(on: app.db)))
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("Each fork gets its own name and variables and inherits everything else")
    func forksDiverge() async throws {
        try await withFixture { fixture in
            let response = try await fixture.fork(
                Body(
                    forks: [
                        .init(name: "attempt-a", env: ["TASK": "a", "SHARED": "fork"]),
                        .init(env: ["TASK": "b"]),
                    ],
                    env: ["SHARED": "batch", "MODEL": "m"], ttlSeconds: 900))
            #expect(response.status == .accepted)
            let forks = try response.content.decode(ForkSandboxSnapshotResponse.self).forks
            #expect(forks.map(\.resource.name) == ["attempt-a", "prepared-fork-2"])

            var stored: [Sandbox] = []
            for fork in forks {
                stored.append(try #require(await Sandbox.find(fork.resource.id, on: fixture.app.db)))
            }
            #expect(stored[0].env == ["SHARED": "fork", "KEPT": "source", "MODEL": "m", "TASK": "a"])
            #expect(stored[1].env == ["SHARED": "batch", "KEPT": "source", "MODEL": "m", "TASK": "b"])
            let projectID = try fixture.project.requireID()
            for fork in stored {
                #expect(fork.$project.id == projectID)
                #expect(fork.environment == fixture.source.environment)
                #expect(fork.image == fixture.source.image)
                #expect(fork.cpus == fixture.source.cpus)
                #expect(fork.memory == fixture.source.memory)
                #expect(fork.ttlSeconds == 900)
                #expect(fork.restoredFromSnapshotId == fixture.snapshot.id)
            }
        }
    }

    @Test("A count makes numbered copies with their own network addresses")
    func forksByCount() async throws {
        try await withFixture(networked: true) { fixture in
            let response = try await fixture.fork(Body(count: 3, name: "attempt"))
            #expect(response.status == .accepted)
            let forks = try response.content.decode(ForkSandboxSnapshotResponse.self).forks
            #expect(forks.map(\.resource.name) == ["attempt-1", "attempt-2", "attempt-3"])

            let ids = forks.compactMap(\.resource.id)
            let interfaces = try await SandboxNetworkInterface.query(on: fixture.app.db)
                .filter(\.$sandbox.$id ~~ ids).with(\.$addresses).all()
            #expect(interfaces.count == 3)
            #expect(Set(interfaces.map(\.macAddress)).count == 3)
            #expect(Set(interfaces.flatMap { $0.addresses.map(\.address) }).count >= 3)
        }
    }

    @Test("Forks keep the source's security groups unless the request names others")
    func forksKeepSecurityGroups() async throws {
        try await withFixture(networked: true) { fixture in
            let projectID = try fixture.project.requireID()
            let locked = SecurityGroup(projectID: projectID, name: "locked-down")
            let other = SecurityGroup(projectID: projectID, name: "other")
            try await locked.save(on: fixture.app.db)
            try await other.save(on: fixture.app.db)
            let sourceNIC = try #require(
                await SandboxNetworkInterface.query(on: fixture.app.db)
                    .filter(\.$sandbox.$id == fixture.source.requireID()).first())
            try await SandboxInterfaceSecurityGroup(
                interfaceID: sourceNIC.requireID(), securityGroupID: locked.requireID()
            ).save(on: fixture.app.db)

            func groups(of ids: [UUID?]) async throws -> [[UUID]] {
                try await SandboxNetworkInterface.query(on: fixture.app.db)
                    .filter(\.$sandbox.$id ~~ ids.compactMap { $0 }).with(\.$securityGroupMemberships).all()
                    .map { $0.securityGroupMemberships.map(\.$securityGroup.id) }
            }

            let batch = try await fixture.fork(Body(count: 2))
            let inherited = try batch.content.decode(ForkSandboxSnapshotResponse.self).forks
            #expect(try await groups(of: inherited.map(\.resource.id)) == [[locked.requireID()], [locked.requireID()]])

            let named = try await fixture.fork(Body(count: 1, name: "named", securityGroupIds: [other.requireID()]))
            let own = try named.content.decode(ForkSandboxSnapshotResponse.self).forks
            #expect(try await groups(of: own.map(\.resource.id)) == [[other.requireID()]])

            // A single fork made through sandbox creation follows the same rule.
            struct Create: Content {
                let name: String
                let projectId: UUID
                let environment: String
                let restoreFrom: UUID
            }
            var single: UUID?
            try await fixture.app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    Create(
                        name: "single", projectId: projectID, environment: fixture.source.environment,
                        restoreFrom: fixture.snapshot.requireID()))
            } afterResponse: { response in
                #expect(response.status == .accepted)
                single = try response.content.decode(AcceptedMutation<SandboxDetailResponse>.self).resource.id
            }
            #expect(try await groups(of: [single]) == [[locked.requireID()]])
        }
    }

    @Test("A single fork takes the name as given")
    func singleForkIsNotNumbered() async throws {
        try await withFixture { fixture in
            let response = try await fixture.fork(Body(count: 1, name: "solo"))
            #expect(response.status == .accepted)
            #expect(try await fixture.storedForks().map(\.name) == ["solo"])
        }
    }

    @Test("A long base name is shortened to make room for the ending")
    func longNamesAreShortened() async throws {
        let long = String(repeating: "n", count: Validate.nameLength)
        try await withFixture { fixture in
            fixture.source.name = long
            try await fixture.source.save(on: fixture.app.db)
            #expect(try await fixture.fork(Body(count: 1)).status == .accepted)
            #expect(try await fixture.fork(Body(count: 2, name: long)).status == .accepted)
            let names = try await fixture.storedForks().map(\.name)
            #expect(names.allSatisfy { $0.count == Validate.nameLength })
            #expect(Set(names.map { $0.drop { $0 == "n" } }) == ["-fork", "-1", "-2"])
        }
    }

    @Test("A batch the quota cannot hold creates nothing")
    func quotaIsAllOrNone() async throws {
        try await withFixture { fixture in
            // Room for the source and two forks, not three.
            _ = try await TestDataBuilder(db: fixture.app.db).createResourceQuota(
                name: "three sandboxes", maxVCPUs: fixture.source.cpus * 3, project: fixture.project)

            let refused = try await fixture.fork(Body(count: 3))
            #expect(refused.status == .forbidden || refused.status == .conflict)
            #expect(refused.body.string.contains("None of the 3 sandboxes were created"))
            #expect(try await fixture.storedForks().isEmpty)

            let admitted = try await fixture.fork(Body(count: 2))
            #expect(admitted.status == .accepted)
            #expect(try await fixture.storedForks().count == 2)
        }
    }

    @Test(
        "A malformed batch is refused before anything is created",
        arguments: [
            Body(),
            Body(count: 2, forks: [.init()]),
            Body(count: 0),
            Body(forks: []),
            Body(count: SandboxCreationWorkflow.maxForksPerRequest + 1),
            Body(forks: [.init(name: "ok"), .init(env: ["NOT=A=KEY": "x"])]),
            Body(count: 1, ttlSeconds: 0),
        ])
    func malformedBatches(body: Body) async throws {
        try await withFixture { fixture in
            let response = try await fixture.fork(body)
            #expect(response.status == .badRequest)
            let created = try await fixture.storedForks()
            #expect(created.isEmpty)
        }
    }

    @Test("Repeating a batch with its idempotency key returns the same forks")
    func idempotentReplay() async throws {
        try await withFixture { fixture in
            let key = UUID().uuidString
            let first = try await fixture.fork(Body(count: 2), idempotencyKey: key)
            let second = try await fixture.fork(Body(count: 2), idempotencyKey: key)
            #expect(first.status == .accepted)
            #expect(second.status == .accepted)
            let ids = try [first, second].map {
                try $0.content.decode(ForkSandboxSnapshotResponse.self).forks.map(\.resource.id)
            }
            #expect(ids[0] == ids[1])
            #expect(try await fixture.storedForks().count == 2)
        }
    }

    @Test("A repeated batch shows its forks as they are now, and keeps a deleted one")
    func replayReflectsCurrentState() async throws {
        try await withFixture { fixture in
            let key = UUID().uuidString
            let first = try await fixture.fork(Body(count: 2), idempotencyKey: key)
                .content.decode(ForkSandboxSnapshotResponse.self).forks
            let forks = try await fixture.storedForks()
            forks[0].name = "renamed"
            try await forks[0].save(on: fixture.app.db)
            try await forks[1].delete(on: fixture.app.db)

            // Legacy idempotency payloads do not have envValuesHidden.
            let claim = try #require(
                try await IdempotencyKey.query(on: fixture.app.db).filter(\.$key == key).first())
            let cached = try #require(claim.responseBody)
            var envelope = try #require(JSONSerialization.jsonObject(with: cached) as? [String: Any])
            var legacyForks = try #require(envelope["forks"] as? [[String: Any]])
            for index in legacyForks.indices {
                var resource = try #require(legacyForks[index]["resource"] as? [String: Any])
                resource.removeValue(forKey: "envValuesHidden")
                legacyForks[index]["resource"] = resource
            }
            envelope["forks"] = legacyForks
            claim.responseBody = try JSONSerialization.data(withJSONObject: envelope)
            try await claim.save(on: fixture.app.db)

            let response = try await fixture.fork(Body(count: 2), idempotencyKey: key)
            #expect(response.status == .accepted)
            let second = try response.content.decode(ForkSandboxSnapshotResponse.self).forks
            #expect(second.map(\.resource.id) == first.map(\.resource.id))
            #expect(second.map(\.mutationId) == first.map(\.mutationId))
            #expect(second.map(\.targetGeneration) == first.map(\.targetGeneration))
            #expect(second.map(\.resource.name) == ["renamed", first[1].resource.name])
            #expect(!first[1].resource.env.isEmpty)
            #expect(second[0].resource.env == first[0].resource.env)
            #expect(!second[0].resource.envValuesHidden)
            #expect(second[1].resource.env == first[1].resource.env.mapValues { _ in "" })
            #expect(second[1].resource.envValuesHidden)
        }
    }

    @Test("A batch that was accepted before sandboxes had labels can still be repeated")
    func replayOfOlderResponse() async throws {
        try await withFixture { fixture in
            let key = UUID().uuidString
            let first = try await fixture.fork(Body(count: 1), idempotencyKey: key)
                .content.decode(ForkSandboxSnapshotResponse.self).forks
            let stored = try #require(
                try await IdempotencyKey.query(on: fixture.app.db).filter(\.$key == key).first())
            let saved = try #require(stored.responseBody)
            var body = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
            var forks = try #require(body["forks"] as? [[String: Any]])
            var sandbox = try #require(forks[0]["resource"] as? [String: Any])
            #expect(sandbox.removeValue(forKey: "labels") != nil)
            #expect(sandbox.removeValue(forKey: "annotations") != nil)
            forks[0]["resource"] = sandbox
            body["forks"] = forks
            stored.responseBody = try JSONSerialization.data(withJSONObject: body)
            try await stored.save(on: fixture.app.db)

            let response = try await fixture.fork(Body(count: 1), idempotencyKey: key)
            #expect(response.status == .accepted)
            let second = try response.content.decode(ForkSandboxSnapshotResponse.self).forks
            #expect(second.map(\.resource.id) == first.map(\.resource.id))
            #expect(second[0].resource.labels == [:])
        }
    }

    /// The person owns the fork, so forking hands them the source's memory and
    /// files. Neither way in may ask less than downloading those does.
    @Test("Someone who can only read the source cannot fork it into their own project")
    func viewerCannotForkIntoOwnProject() async throws {
        struct Create: Content {
            let name: String
            let projectId: UUID
            let restoreFrom: UUID
        }
        try await withFixture { fixture in
            let db = fixture.app.db
            let builder = TestDataBuilder(db: db)
            let person = try await builder.createUser(username: "fork-taker", email: "fork-taker@example.com")
            let own = try await builder.createProject(
                name: "Own", description: "Theirs", organization: fixture.organization)
            func grant(_ role: IAMRole, on project: Project) async throws {
                try await RoleBindingService.grant(
                    principalType: .user, principalID: person.requireID(), role: role,
                    nodeType: .project, nodeID: project.requireID(), createdBy: nil, on: db)
            }
            try await grant(.viewer, on: fixture.project)
            try await grant(.admin, on: own)
            let token = try await person.generateAPIKey(on: db)
            let ownID = try own.requireID()

            func attempts() async throws -> [HTTPStatus] {
                var statuses: [HTTPStatus] = []
                try await fixture.app.test(.POST, "/api/sandboxes") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        Create(name: "taken", projectId: ownID, restoreFrom: fixture.snapshot.requireID()))
                } afterResponse: {
                    statuses.append($0.status)
                }
                try await statuses.append(
                    fixture.fork(Body(count: 1, projectId: ownID), token: token).status)
                return statuses
            }

            #expect(try await attempts() == [.forbidden, .forbidden])
            #expect(try await fixture.storedForks().isEmpty)

            try await grant(.editor, on: fixture.project)
            #expect(try await attempts() == [.accepted, .accepted])
            #expect(try await fixture.storedForks().allSatisfy { $0.$project.id == ownID })
        }
    }

    /// Reading the checkpoint is not enough: the forks land in a project.
    @Test("Someone who can only read the source cannot fork it")
    func viewerIsRefused() async throws {
        try await withFixture { fixture in
            let db = fixture.app.db
            let viewer = try await TestDataBuilder(db: db).createUser(
                username: "fork-viewer", email: "fork-viewer@example.com")
            try await RoleBindingService.grant(
                principalType: .user, principalID: viewer.requireID(), role: .viewer,
                nodeType: .project, nodeID: fixture.project.requireID(), createdBy: nil, on: db)
            let response = try await fixture.fork(Body(count: 1), token: viewer.generateAPIKey(on: db))
            #expect(response.status == .forbidden)
            #expect(try await fixture.storedForks().isEmpty)
        }
    }

    @Test("A batch waits for the checkpoint's credential to expire")
    func credentialFence() async throws {
        try await withFixture { fixture in
            fixture.snapshot.guestCredentialNotAfter = Date().addingTimeInterval(1800)
            try await fixture.snapshot.save(on: fixture.app.db)
            let response = try await fixture.fork(Body(count: 2))
            #expect(response.status == .conflict)
            #expect(response.headers.first(name: "Retry-After") != nil)
            #expect(try await fixture.storedForks().isEmpty)
        }
    }

    @Test("A single fork through sandbox creation may set variables too")
    func restoreFromAcceptsVariables() async throws {
        struct Create: Content {
            let name: String
            let restoreFrom: UUID
            let projectId: UUID
            let env: [String: String]
        }
        try await withFixture { fixture in
            try await fixture.app.test(.POST, "/api/sandboxes") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(
                    Create(
                        name: "one", restoreFrom: fixture.snapshot.requireID(),
                        projectId: fixture.project.requireID(), env: ["TASK": "one"]))
            } afterResponse: { response in
                #expect(response.status == .accepted)
            }
            #expect(
                try await fixture.storedForks().map(\.env) == [
                    ["SHARED": "source", "KEPT": "source", "TASK": "one"]
                ])
        }
    }

    @Test("A fork can't be created stopped")
    func forkRefusesToStayStopped() async throws {
        struct Create: Content {
            let name: String
            let restoreFrom: UUID
            let projectId: UUID
            let start: Bool
        }
        try await withFixture { fixture in
            for (start, expected) in [(false, HTTPStatus.badRequest), (true, .accepted)] {
                try await fixture.app.test(.POST, "/api/sandboxes") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                    try req.content.encode(
                        Create(
                            name: "one", restoreFrom: fixture.snapshot.requireID(),
                            projectId: fixture.project.requireID(), start: start))
                } afterResponse: { response in
                    #expect(response.status == expected)
                }
            }
            #expect(try await fixture.storedForks().count == 1)
        }
    }

    /// The guest hands commands the environment held in the checkpoint, so a
    /// fork's variables travel with each command instead.
    @Test("Commands in a fork carry its variables, and the request's own win")
    func commandEnvironment() {
        let sandbox = Sandbox()
        sandbox.env = ["TASK": "a", "MODEL": "m"]
        #expect(sandbox.execEnvironment(overlaying: ["X": "1"]) == ["X": "1"])
        #expect(sandbox.execEnvironment(overlaying: nil) == nil)

        sandbox.restoredFromSnapshotId = UUID()
        #expect(sandbox.execEnvironment(overlaying: nil) == ["TASK": "a", "MODEL": "m"])
        #expect(sandbox.execEnvironment(overlaying: ["TASK": "b"]) == ["TASK": "b", "MODEL": "m"])

        // The guest would read this inherited key as a value for TASK.
        sandbox.env = ["TASK=X": "a", "MODEL": "m"]
        #expect(sandbox.execEnvironment(overlaying: ["TASK": "b"]) == ["TASK": "b", "MODEL": "m"])
    }

    /// The size check has to see what the guest will be sent, not only what
    /// the request carried.
    @Test("A command is refused when the fork's variables push it past the guest frame")
    func commandFrameCountsForkVariables() async throws {
        struct Exec: Content { let command: [String] }
        try await withFixture { fixture in
            #expect(try await fixture.fork(Body(count: 1)).status == .accepted)
            let fork = try #require(try await fixture.storedForks().first)
            // Each slash is escaped on the wire, so this is about 1.6 MiB.
            let slashes = String(repeating: "/", count: 4096)
            fork.env = Dictionary(uniqueKeysWithValues: (0..<200).map { ("K\($0)", slashes) })
            try await fork.save(on: fixture.app.db)
            try await fixture.app.test(.POST, "/api/sandboxes/\(fork.requireID())/exec") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                try req.content.encode(Exec(command: ["/bin/true"]))
            } afterResponse: { response in
                #expect(response.status == .badRequest)
                #expect(response.body.string.contains("encode to"))
            }
        }
    }
}
