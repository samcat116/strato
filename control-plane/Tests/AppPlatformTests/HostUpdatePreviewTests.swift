import AppTestSupport
import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("What an update would do to each host", .serialized, .postgresFixture)
struct HostUpdatePreviewTests {
    private struct Lab {
        let app: Application
        let token: String

        func add(_ name: String, version: String = "v1.2.0", isAble: Bool = true) async throws -> Agent {
            _ = try await TestDataBuilder(db: app.db).registerAgent(
                on: app, named: name, version: version, architecture: .x86_64,
                protocolCapabilities: isAble ? [AgentProtocolCompatibility.updatePreview] : [],
                operatingSystem: .linux)
            return try #require(try await Agent.query(on: app.db).filter(\.$name == name).first())
        }

        func call(_ method: HTTPMethod, _ path: String, expecting status: HTTPStatus) async throws
            -> ReleaseHostsResponse?
        {
            var answer: ReleaseHostsResponse?
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { response in
                #expect(response.status == status, "\(response.body.string)")
                answer = try? response.content.decode(ReleaseHostsResponse.self)
            }
            return answer
        }
        func check() async throws -> ReleaseHostsResponse {
            try #require(try await call(.POST, "/api/release/actions/check-hosts", expecting: .accepted))
        }
        func host(_ name: String) async throws -> ReleaseHost {
            let answer = try #require(try await call(.GET, "/api/release/hosts", expecting: .ok))
            return try #require(answer.hosts.first { $0.name == name })
        }
        func question(for agent: Agent) async throws -> DesiredAgentUpdate? {
            let sync = try #require(
                try await app.desiredStateAssembler.assemble(agentId: agent.requireID().uuidString))
            return sync.hasPreviewedAgentUpdate ? sync.previewedAgentUpdate : nil
        }
        func beat(_ agent: Agent, _ answer: AgentUpdatePreview?) async throws {
            try await app.agentService.updateAgentHeartbeat(
                AgentHeartbeatMessage(
                    agentId: agent.requireID().uuidString, resources: agent.resources, updatePreview: answer),
                fromAgentKey: agent.identity.key)
        }
    }

    private func withLab(target: String? = "v1.3.0", _ test: @escaping (Lab) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "preview-admin", email: "preview@example.com", isSystemAdmin: true)
            _ = try await builder.createOrganization(name: "Preview")
            if let target {
                app.releaseCheck = ReleaseCheck(
                    isEnabled: true, version: "v1.2.0", gitSHA: "unknown", logger: app.logger
                ) { _ in
                    ClientResponse(
                        status: .ok,
                        body: ByteBuffer(
                            string: #"{"tag_name":"\#(target)","assets":[{"name":"agent-manifest.json"}]}"#))
                }
            }
            app.agentArtifactResolver = AgentArtifactResolver { version, _, _ in
                ResolvedAgentArtifact(
                    url: "https://example.test/\(version)", sha256: "ab", kind: .tarball,
                    tarballMember: "strato-agent")
            }
            try await test(Lab(app: app, token: try await admin.generateAPIKey(on: app.db)))
        }
    }

    @Test("A host is asked once, answers with its heartbeat, and isn't asked again until somebody wants to know")
    func asksAndAnswers() async throws {
        try await withLab { lab in
            let agent = try await lab.add("able")
            _ = try await lab.add("current", version: "1.3.0")
            _ = try await lab.add("old", isAble: false)
            #expect(try await lab.host("able").state == .unchecked)
            #expect(try await lab.question(for: agent) == nil)

            let asked = try await lab.check()
            #expect(asked.version == "v1.3.0")
            #expect(asked.hosts.map(\.state) == [.checking, .current, .unsupported])
            let question = try #require(try await lab.question(for: agent))
            #expect(question.targetVersion == "v1.3.0" && question.artifactURL == "https://example.test/v1.3.0")
            // Asking twice doesn't start over.
            _ = try await lab.check()
            #expect(try await lab.question(for: agent)?.assignedAtMs == question.assignedAtMs)

            let setup = HostSetupReport(
                mode: "managed",
                changes: [HostSetupChange(id: "frr-daemons", summary: "Restart FRR.", needsOperator: true)],
                recentChanges: [
                    HostSetupPastChange(
                        id: "alloy", summary: "Install Alloy.", at: Date(timeIntervalSince1970: 1_798_600_000),
                        version: "v1.2.0", automatic: true)
                ])
            func answer(_ requestedAtMs: Int64) -> AgentUpdatePreview {
                AgentUpdatePreview(
                    targetVersion: "v1.3.0", requestedAtMs: requestedAtMs, hostSetup: setup,
                    obstacles: [AgentUpdateObstacle(summary: "Open vSwitch is too old", changeId: "ovs")])
            }
            // The answer to an earlier question.
            try await lab.beat(agent, answer(question.assignedAtMs - 1))
            #expect(try await lab.host("able").state == .checking)

            try await lab.beat(agent, answer(question.assignedAtMs))
            let host = try await lab.host("able")
            #expect(host.state == .checked && host.checkedAt != nil && host.failure == nil)
            #expect(host.hostSetup == setup)
            #expect(host.obstacles == [.init(summary: "Open vSwitch is too old", changeId: "ovs")])
            #expect(try await lab.question(for: agent) == nil)

            // An ordinary heartbeat keeps the answer, and a new question replaces it.
            try await lab.beat(agent, nil)
            #expect(try await lab.host("able").state == .checked)
            #expect(try await lab.check().hosts.first?.state == .checking)
        }
    }

    @Test("A failure, and an agent that says nothing for too long, are told")
    func failures() async throws {
        try await withLab { lab in
            let agent = try await lab.add("able")
            _ = try await lab.check()
            let question = try #require(try await lab.question(for: agent))
            try await lab.beat(
                agent,
                AgentUpdatePreview(
                    targetVersion: "v1.3.0", requestedAtMs: question.assignedAtMs, failure: "no room on the disk"))
            let failed = try await lab.host("able")
            #expect(failed.state == .failed && failed.failure == "no room on the disk")

            _ = try await lab.check()
            try await lab.app.db.requireSQL().raw(
                """
                UPDATE agents SET update_preview = jsonb_set(update_preview::jsonb, '{requestedAtMs}',
                    to_jsonb((update_preview::jsonb->>'requestedAtMs')::bigint - 601000))
                """
            ).run()
            let silent = try await lab.host("able")
            #expect(silent.state == .failed)
            #expect(silent.failure == "The agent didn't answer within 10 minutes")
            #expect(try await lab.question(for: agent) == nil)
            #expect(try await lab.check().hosts.first?.state == .checking)
        }
    }

    @Test("Nothing is asked without a version to update to, or without a file for the hosts")
    func nothingToAsk() async throws {
        try await withLab(target: nil) { lab in
            _ = try await lab.add("able")
            let answer = try #require(try await lab.call(.GET, "/api/release/hosts", expecting: .ok))
            #expect(answer.version == nil && answer.hosts.isEmpty)
            _ = try await lab.call(.POST, "/api/release/actions/check-hosts", expecting: .conflict)
        }
        try await withLab { lab in
            _ = try await lab.add("able")
            lab.app.agentArtifactResolver = AgentArtifactResolver { _, _, _ in throw Abort(.badGateway) }
            _ = try await lab.call(.POST, "/api/release/actions/check-hosts", expecting: .badGateway)
            #expect(try await lab.host("able").state == .unchecked)
        }
    }

    @Test("A check that was overtaken by a newer one changes nothing")
    func olderQuestion() async throws {
        try await withLab { lab in
            let agent = try await lab.add("able")
            var instants: [ClusterInstant] = []
            for _ in 1...3 {
                instants.append(try await ClusterClock.read(on: lab.app.db))
                try await Task.sleep(for: .milliseconds(5))
            }
            func ask(_ version: String, _ instant: ClusterInstant) async throws -> Bool {
                try await HostUpdatePreview(version: version, at: instant)
                    .request(from: agent.requireID(), at: instant, on: lab.app.db)
            }
            #expect(try await ask("v1.3.0", instants[1]))
            #expect(try await !ask("v1.4.0", instants[0]))
            #expect(try await ask("v1.4.0", instants[2]))
        }
    }

    @Test("What Strato clears before the update is no obstacle, but only when it may change the host first")
    func obstacles() async throws {
        try await withLab { lab in
            let agent = try await lab.add("able")
            _ = try await lab.check()
            let question = try #require(try await lab.question(for: agent))
            try await lab.beat(
                agent,
                AgentUpdatePreview(
                    targetVersion: "v1.3.0", requestedAtMs: question.assignedAtMs,
                    hostSetup: HostSetupReport(
                        mode: "managed",
                        changes: [
                            HostSetupChange(id: "coredns", summary: "Install CoreDNS."),
                            HostSetupChange(id: "packages", summary: "Install frr.", needsOperator: true),
                        ], makesChanges: true),
                    obstacles: [
                        AgentUpdateObstacle(summary: "No CoreDNS", changeId: "coredns"),
                        AgentUpdateObstacle(summary: "No FRR", changeId: "packages"),
                        AgentUpdateObstacle(summary: "Unreadable", stopsHostSetup: true),
                    ]))
            func obstacles(autoUpdate: Bool, hasTurn: Bool? = nil) async throws -> [String] {
                let agent = try #require(try await Agent.find(agent.requireID(), on: lab.app.db))
                agent.autoUpdate = autoUpdate
                agent.assignUpdate(version: "v1.3.0", source: .rollout, at: try await ClusterClock.read(on: lab.app.db))
                agent.updateHealthBaseline?.hasHostSetupTurn = hasTurn
                try await agent.save(on: lab.app.db)
                return try await lab.host("able").obstacles.map(\.summary)
            }
            #expect(try await obstacles(autoUpdate: true) == ["No FRR", "Unreadable"])
            #expect(try await obstacles(autoUpdate: false) == ["No CoreDNS", "No FRR"])
            // Parked, while another host has its turn.
            #expect(try await obstacles(autoUpdate: true, hasTurn: false) == ["No CoreDNS", "No FRR"])
        }
    }

    @Test("Only what runs on a host is counted as stopping there")
    func countsWhatRuns() async throws {
        try await withLab { lab in
            let hostID = try await lab.add("able").requireID().uuidString
            let builder = TestDataBuilder(db: lab.app.db)
            let organization = try await builder.createOrganization(name: "Counted")
            let project = try await builder.createProject(
                name: "Counted", description: "", organization: organization)
            for (index, status) in [VMStatus.running, .paused, .shutdown].enumerated() {
                let vm = try await builder.createVM(name: "vm-\(index)", project: project)
                vm.hypervisorId = hostID
                vm.status = status
                try await vm.save(on: lab.app.db)
            }
            for (index, status) in [SandboxStatus.running, .stopped, .suspended, .exited].enumerated() {
                let sandbox = try await builder.createSandbox(name: "sandbox-\(index)", project: project)
                sandbox.hypervisorId = hostID
                sandbox.status = status
                try await sandbox.save(on: lab.app.db)
            }
            let host = try await lab.host("able")
            #expect(host.runningVMs == 2)
            #expect(host.sandboxes == 1)
        }
    }
}
