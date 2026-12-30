import AppTestSupport
import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// Emptying a host before work that interrupts its VMs (#2133, ADR 0026).
@Suite("Emptying a host", .serialized, .postgresFixture)
struct AgentDrainTests {
    private typealias Lab = LiveMigrationLab

    private func send(
        _ method: HTTPMethod, _ path: String, on lab: Lab, token: String? = nil, agent: String? = nil
    ) async throws -> (status: HTTPStatus, body: String) {
        var answer: (HTTPStatus, String) = (.ok, "")
        try await lab.app.test(method, "/api/agents/\(agent ?? lab.source)/\(path)") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token ?? lab.fixture.token)
        } afterResponse: { response in
            answer = (response.status, response.body.string)
        }
        return answer
    }

    private func drain(
        _ method: HTTPMethod, _ path: String, on lab: Lab, token: String? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> AgentDrainResponse {
        let answer = try await send(method, path, on: lab, token: token)
        #expect(
            answer.status == (method == .POST ? .accepted : .ok), "\(answer.body)", sourceLocation: sourceLocation)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AgentDrainResponse.self, from: Data(answer.body.utf8))
    }

    private func outcomes(_ drain: AgentDrainResponse) -> [String: AgentDrainOutcome] {
        Dictionary(uniqueKeysWithValues: drain.workloads.map { ($0.name ?? "?", $0.outcome) })
    }

    private func activeMoves(_ lab: Lab) async throws -> [VMMigration] {
        try await VMMigration.query(on: lab.app.db).filter(\.$status ~~ VMMigrationStatus.active)
            .sort(\.$createdAt).all()
    }

    /// Makes every waiting VM due, and lets the drain take one step.
    private func step(_ lab: Lab) async throws {
        try await AgentDrainItem.query(on: lab.app.db).set(\.$nextTryAt, to: .distantPast).update()
        await AgentDrainService(app: lab.app).sweep()
    }

    private func agent(_ id: String, _ lab: Lab) async throws -> Agent {
        try #require(await Agent.find(UUID(uuidString: id), on: lab.app.db))
    }

    // MARK: - New work

    @Test("A cordoned host gets no new VMs, volumes or moves, and gets them again afterwards")
    func cordon() async throws {
        try await withLiveMigrationLab { lab in
            let projectID = try lab.fixture.project.requireID()
            func hosts() async -> Set<String> {
                Set(await lab.app.workloadPlacement.schedulableAgentsFromDatabase(serving: projectID).map(\.id))
            }
            #expect(await hosts() == [lab.source, lab.target])

            #expect(try await send(.POST, "actions/cordon", on: lab, agent: lab.target).status == .noContent)
            #expect(try await send(.POST, "actions/cordon", on: lab, agent: lab.target).status == .noContent)
            #expect(await hosts() == [lab.source])
            let closed = try await agent(lab.target, lab)
            #expect(VolumeService.selectVolumeAgent(from: [closed], at: .testing(Date())) == nil)
            #expect(try await lab.app.db.transaction { try await Agent.acceptsNewWork(lab.target, on: $0) } == false)
            await #expect { try await lab.start(to: lab.target) } throws: {
                ($0 as? any AbortError)?.reason.contains("cordoned") == true
            }
            await #expect { try await lab.start() } throws: { ($0 as? VMMoveRefusal)?.cause == .hosts }

            #expect(try await send(.POST, "actions/uncordon", on: lab, agent: lab.target).status == .noContent)
            #expect(await hosts() == [lab.source, lab.target])
            _ = try await lab.start()
        }
    }

    @Test("What a cordoned host already has goes on, and the agent list says so")
    func cordonedHostKeepsItsVMs() async throws {
        try await withLiveMigrationLab { lab in
            _ = try await send(.POST, "actions/cordon", on: lab)
            #expect(try await lab.desired(lab.source).vms.values.count == 1)
            let answer = try await send(.GET, "", on: lab)
            #expect(answer.body.contains(#""cordoned":true"#))
            #expect(!answer.body.contains("drainStatus"))
        }
    }

    // MARK: - The whole way

    @Test("The plan names what moves and what stays, and changes nothing")
    func plan() async throws {
        try await withLiveMigrationLab { lab in
            let withTPM = try await lab.addVM("with-tpm")
            withTPM.tpmEnabled = true
            try await withTPM.save(on: lab.app.db)
            let busy = try await lab.addVM("busy")
            busy.generation = 2
            try await busy.save(on: lab.app.db)
            let off = try await lab.addVM("off")
            off.setStatus(.shutdown)
            off.desiredStatus = .shutdown
            try await off.save(on: lab.app.db)
            let booting = try await lab.addVM("booting")
            booting.setStatus(.shutdown)
            try await booting.save(on: lab.app.db)
            for (name, status) in [("worker", SandboxStatus.running), ("asleep", .suspended)] {
                let sandbox = try await lab.builder.createSandbox(name: name, project: lab.fixture.project)
                sandbox.hypervisorId = lab.source
                sandbox.status = status
                sandbox.desiredStatus = status == .running ? .running : .suspended
                try await sandbox.save(on: lab.app.db)
            }

            let plan = try await drain(.GET, "drain", on: lab)
            #expect(plan.status == nil)
            #expect(!plan.cordoned)
            #expect(
                outcomes(plan) == [
                    "traveller": .moves, "with-tpm": .stays, "busy": .waits, "booting": .waits, "off": .off,
                    "worker": .stays, "asleep": .off,
                ])
            let reasons = Dictionary(uniqueKeysWithValues: plan.workloads.map { ($0.name, $0.reason) })
            #expect(reasons["with-tpm"] == "Its TPM state is kept on its current host.")
            #expect(reasons["busy"] == "An earlier change to it has not been applied yet.")
            #expect(reasons["booting"] == "It is not running yet.")
            #expect(reasons["worker"] == "Sandboxes cannot move to another host.")
            #expect(reasons["traveller"] == .some(nil))
            #expect(try await activeMoves(lab).isEmpty)
            #expect(try await !agent(lab.source, lab).cordoned)
        }
    }

    @Test("The plan says which VMs wait for a newer agent, and still lists the others")
    func outdatedAgents() async throws {
        try await withLiveMigrationLab { lab in
            let network = LogicalNetwork(
                name: "six", subnet: nil, gateway: nil, subnet6: "fd00:66::/64", gateway6: "fd00:66::1",
                projectID: try lab.fixture.project.requireID(), siteID: try lab.site.requireID())
            try await network.save(on: lab.app.db)
            let six = try await lab.addVM("six")
            try await VMNetworkInterface(
                vmID: six.requireID(), logicalNetworkID: network.requireID(), macAddress: "52:54:00:00:00:01"
            ).save(on: lab.app.db)

            func plan() async throws -> [String: String?] {
                let plan = try await drain(.GET, "drain", on: lab)
                #expect(outcomes(plan) == ["traveller": .moves, "six": .waits])
                return Dictionary(uniqueKeysWithValues: plan.workloads.map { ($0.name ?? "?", $0.reason) })
            }
            // The first host is the site's network controller.
            #expect(try await plan()["six"]??.contains("Update the agent.") == true)
            try await lab.app.db.requireSQL().raw(
                """
                UPDATE agents SET protocol_capabilities =
                    protocol_capabilities::jsonb || to_jsonb(\(bind: AgentProtocolCompatibility.ipv6OnlyNetworks)::text)
                WHERE id = \(bind: #require(UUID(uuidString: lab.source)))
                """
            ).run()
            #expect(try await plan()["six"]??.contains("too old for the VM's network") == true)
        }
    }

    @Test("A host is emptied two VMs at a time, and what cannot move is left alone")
    func wholeDrain() async throws {
        try await withLiveMigrationLab { lab in
            for name in ["b", "c"] { _ = try await lab.addVM(name) }
            let withTPM = try await lab.addVM("with-tpm")
            withTPM.tpmEnabled = true
            try await withTPM.save(on: lab.app.db)

            let started = try await drain(.POST, "actions/drain", on: lab)
            #expect(started.cordoned)
            #expect(started.status == .running)
            #expect(started.requestedById == lab.user.id)
            #expect(started.workloads.count { $0.outcome == .moving } == 2)
            #expect(started.workloads.count { $0.outcome == .moves } == 1)
            #expect(outcomes(started)["with-tpm"] == .stays)
            #expect(try await activeMoves(lab).allSatisfy { $0.requestedByID == lab.user.id })

            // A place is only free once a move has ended on both sides.
            try await step(lab)
            #expect(try await activeMoves(lab).count == 2)
            for migration in try await activeMoves(lab) { try await lab.arrive(migration) }
            try await step(lab)
            #expect(try await activeMoves(lab).count == 1)
            for migration in try await activeMoves(lab) { try await lab.arrive(migration) }
            try await step(lab)

            let done = try await drain(.GET, "drain", on: lab)
            #expect(done.status == .finished)
            #expect(done.endedAt != nil)
            #expect(outcomes(done) == ["traveller": .moved, "b": .moved, "c": .moved, "with-tpm": .stays])
            let left = try await VM.query(on: lab.app.db).filter(\.$hypervisorId == lab.source).all()
            #expect(left.map(\.name) == ["with-tpm"])
            #expect(left.first?.status == .running)

            #expect(try await send(.POST, "actions/uncordon", on: lab).status == .noContent)
            let after = try await drain(.GET, "drain", on: lab)
            #expect(after.status == nil)
            #expect(!after.cordoned)
            #expect(outcomes(after) == ["with-tpm": .stays])
            #expect(try await AgentDrainItem.query(on: lab.app.db).count() == 0)
        }
    }

    @Test("The end of a move starts the next one without waiting for a maintenance pass")
    func nextMoveStartsAtOnce() async throws {
        try await withLiveMigrationLab { lab in
            for name in ["b", "c"] { _ = try await lab.addVM(name) }
            _ = try await drain(.POST, "actions/drain", on: lab)
            let first = try await activeMoves(lab)
            #expect(first.count == 2)
            try await lab.arrive(try #require(first.first))
            for _ in 0..<100 where try await VMMigration.query(on: lab.app.db).count() < 3 {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(try await activeMoves(lab).count == 2)
        }
    }

    @Test("Stopping lets started moves finish and starts no others")
    func stop() async throws {
        try await withLiveMigrationLab { lab in
            for name in ["b", "c"] { _ = try await lab.addVM(name) }
            _ = try await drain(.POST, "actions/drain", on: lab)
            let stopped = try await drain(.DELETE, "actions/drain", on: lab)
            #expect(stopped.status == .stopped)
            #expect(stopped.cordoned)
            #expect(stopped.workloads.count { $0.outcome == .moving } == 2)
            for migration in try await activeMoves(lab) { try await lab.arrive(migration) }
            try await step(lab)
            #expect(try await activeMoves(lab).isEmpty)
            let after = try await drain(.GET, "drain", on: lab)
            #expect(after.workloads.count { $0.outcome == .moved } == 2)
            #expect(after.workloads.count { $0.outcome == .moves } == 1)

            // And on again.
            let resumed = try await drain(.POST, "actions/drain", on: lab)
            #expect(resumed.status == .running)
            #expect(resumed.workloads.count { $0.outcome == .moving } == 1)
        }
    }

    // MARK: - What goes wrong

    @Test("A move that fails is tried three times, and a cancelled one is not tried again")
    func failedMoves() async throws {
        try await withLiveMigrationLab { lab in
            _ = try await drain(.POST, "actions/drain", on: lab)
            for attempt in 1...AgentDrainService.moveAttempts {
                let migration = try #require(await activeMoves(lab).first, "attempt \(attempt)")
                try await lab.report(lab.target, migration, .absent, error: "The link broke.")
                try await lab.report(lab.source, migration, .retained, vmStatus: .running, holdsVolume: true)
                #expect(try await lab.current(migration).status == .failed)
                try await step(lab)
                try await step(lab)
            }
            #expect(try await activeMoves(lab).isEmpty)
            let failed = try await drain(.GET, "drain", on: lab)
            #expect(failed.status == .finished)
            #expect(outcomes(failed) == ["traveller": .moves])
            #expect(failed.workloads.first?.reason == "Its last move failed: The link broke.")

            _ = try await drain(.POST, "actions/drain", on: lab)
            let migration = try #require(await activeMoves(lab).first)
            _ = try await lab.service.cancel(migration.requireID(), on: lab.app.db)
            try await lab.report(lab.target, migration, .absent)
            try await lab.report(lab.source, migration, .retained, vmStatus: .running, holdsVolume: true)
            #expect(try await lab.current(migration).status == .cancelled)
            try await step(lab)
            #expect(try await activeMoves(lab).isEmpty)
            #expect(try await agent(lab.source, lab).drainStatus == .finished)
        }
    }

    @Test("A VM that no host takes is given up after a while, and does not hold up the others")
    func noHostForOne() async throws {
        try await withLiveMigrationLab { lab in
            // Unlike its host by the time it is its turn, not when the drain starts.
            _ = try await drain(.POST, "actions/drain", on: lab)
            let first = try #require(await activeMoves(lab).first)
            let late = try await lab.addVM("late")
            try await AgentDrainItem(
                agentID: try #require(UUID(uuidString: lab.source)), vmID: late.requireID(), stays: nil, at: Date()
            ).create(on: lab.app.db)
            _ = try await send(.POST, "actions/cordon", on: lab, agent: lab.target)
            try await step(lab)
            func item() async throws -> AgentDrainItem {
                try #require(
                    await AgentDrainItem.query(on: lab.app.db).filter(\.$vm.$id == late.requireID()).first())
            }
            #expect(try await item().status == .waiting)
            #expect(try await item().reason?.contains("No other host") == true)
            try await lab.arrive(first)
            #expect(try await agent(lab.source, lab).drainStatus == .running)

            let waiting = try await item()
            waiting.waitingSince = Date().addingTimeInterval(-AgentDrainService.patience - 1)
            try await waiting.save(on: lab.app.db)
            try await step(lab)
            #expect(try await item().status == .stays)
            #expect(try await agent(lab.source, lab).drainStatus == .finished)
        }
    }

    @Test("A VM that no host takes when the drain starts moves once one does")
    func hostComesBack() async throws {
        try await withLiveMigrationLab { lab in
            _ = try await send(.POST, "actions/cordon", on: lab, agent: lab.target)
            #expect(outcomes(try await drain(.GET, "drain", on: lab)) == ["traveller": .waits])
            let started = try await drain(.POST, "actions/drain", on: lab)
            #expect(started.status == .running)
            #expect(outcomes(started) == ["traveller": .waits])
            #expect(started.workloads.first?.reason?.contains("No other host") == true)
            _ = try await send(.POST, "actions/uncordon", on: lab, agent: lab.target)
            try await step(lab)
            #expect(outcomes(try await drain(.GET, "drain", on: lab)) == ["traveller": .moving])
        }
    }

    @Test("A VM that somebody else moved away is not moved again from its new host")
    func alreadyLeft() async throws {
        try await withLiveMigrationLab { lab in
            _ = try await send(.POST, "actions/drain", on: lab)
            let source = try #require(UUID(uuidString: lab.source))
            try await lab.arrive(#require(await activeMoves(lab).first))
            let vm = try #require(await VM.find(lab.vmID, on: lab.app.db))
            #expect(vm.hypervisorId == lab.target)
            // As when it left after the drain had last looked. The first host could take it back.
            _ = try await send(.POST, "actions/uncordon", on: lab)
            await #expect(throws: AgentDrainService.HasLeft.self) {
                _ = try await VMMigrationService(app: lab.app).start(
                    vmID: lab.vmID, targetAgentID: nil, requestedByID: nil, on: lab.app.db,
                    admit: { [vmID = lab.vmID] in
                        try await AgentDrainService.admitMove(of: vmID, from: source, on: $0)
                    })
            }
            #expect(try await activeMoves(lab).isEmpty)
        }
    }

    @Test("Replicas that go on with a drain at the same time keep to two moves")
    func simultaneousSteps() async throws {
        try await withLiveMigrationLab { lab in
            for name in ["b", "c", "d", "e"] { _ = try await lab.addVM(name) }
            let agentID = try #require(UUID(uuidString: lab.source))
            let service = AgentDrainService(app: lab.app)
            let everything = try await VM.query(on: lab.app.db).all().compactMap(\.id)
            try await service.start(agentID: agentID, requestedByID: nil, on: lab.app.db) { _ in Set(everything) }
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<4 { group.addTask { await service.advance(agentID: agentID) } }
            }
            #expect(try await activeMoves(lab).count == 2)
        }
    }

    @Test("A VM that was stopped, moved by hand or deleted in the meantime needs nothing more")
    func overtakenByEvents() async throws {
        try await withLiveMigrationLab { lab in
            let byHand = try await lab.addVM("by-hand")
            let off = try await lab.addVM("off")
            let gone = try await lab.addVM("gone")
            let migration = try await lab.service.start(
                vmID: byHand.requireID(), targetAgentID: nil, requestedByID: nil, on: lab.app.db)
            _ = try await lab.start()
            // Those that were under way take both places, so the drain hasn't got to the others.
            _ = try await drain(.POST, "actions/drain", on: lab)
            #expect(try await activeMoves(lab).count == 2)
            off.setStatus(.shutdown)
            off.desiredStatus = .shutdown
            try await off.save(on: lab.app.db)
            try await Volume.query(on: lab.app.db).filter(\.$vm.$id == gone.requireID()).delete()
            try await gone.delete(on: lab.app.db)
            for move in try await activeMoves(lab) { try await lab.arrive(move) }
            try await step(lab)
            let done = try await drain(.GET, "drain", on: lab)
            #expect(done.status == .finished)
            #expect(outcomes(done)["by-hand"] == .moved)
            #expect(outcomes(done)["off"] == .off)
            #expect(try await VMMigration.query(on: lab.app.db).filter(\.$vm.$id == off.requireID()).count() == 0)
            #expect(try await lab.current(migration).status == .succeeded)
        }
    }

    @Test("A host that VMs are on their way to is not emptied yet")
    func arrivingVMs() async throws {
        try await withLiveMigrationLab { lab in
            _ = try await lab.start()
            let answer = try await send(.POST, "actions/drain", on: lab, agent: lab.target)
            #expect(answer.status == .conflict)
            #expect(answer.body.contains("being moved to this host"))
            #expect(try await !agent(lab.target, lab).cordoned)
        }
    }

    @Test("A placement that chose the host just before it was closed goes elsewhere")
    func placementRace() async throws {
        try await withLiveMigrationLab { lab in
            let agentID = try #require(UUID(uuidString: lab.target))
            let service = AgentDrainService(app: lab.app)
            try await lab.app.db.transaction { placement in
                #expect(try await Agent.acceptsNewWork(lab.target, on: placement))
                let closing = Task { try await service.setCordoned(true, agentID: agentID, on: lab.app.db) }
                try await Task.sleep(for: .milliseconds(300))
                // It waits for the placement, which can still commit.
                #expect(try await Agent.query(on: placement).filter(\.$cordoned == true).count() == 0)
                _ = closing
            }
            for _ in 0..<100 where try await !agent(lab.target, lab).cordoned {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(try await agent(lab.target, lab).cordoned)
        }
    }

    // MARK: - Permissions

    @Test("Only those who manage the host may take it out of use or see its plan")
    func permissions() async throws {
        try await withLiveMigrationLab { lab in
            let user = try await lab.builder.createUser(username: "drain-op", email: "drain-op@example.com")
            try await lab.builder.addUserToOrganization(user: user, organization: lab.fixture.organization)
            try await RoleBindingService.grant(
                principalType: .user, principalID: user.requireID(), role: .operator, nodeType: .project,
                nodeID: lab.fixture.project.requireID(), createdBy: nil, on: lab.app.db)
            let token = try await user.generateAPIKey(on: lab.app.db)
            for (method, path) in [
                (HTTPMethod.POST, "actions/cordon"), (.POST, "actions/uncordon"), (.POST, "actions/drain"),
                (.DELETE, "actions/drain"), (.GET, "drain"),
            ] {
                let answer = try await send(method, path, on: lab, token: token)
                #expect(answer.status == .forbidden || answer.status == .notFound, "\(method) \(path)")
            }
            #expect(try await !agent(lab.source, lab).cordoned)
        }
    }

    @Test("A VM that the caller may not move stays, and one they may not see has no name")
    func otherPeoplesVMs() async throws {
        try await withLiveMigrationLab { lab in
            let user = try await lab.builder.createUser(username: "host-admin", email: "host-admin@example.com")
            try await lab.builder.addUserToOrganization(user: user, organization: lab.fixture.organization)
            for host in [lab.source, lab.target] {
                try await RoleBindingService.grant(
                    principalType: .user, principalID: user.requireID(), role: .admin, nodeType: .agent,
                    nodeID: #require(UUID(uuidString: host)), createdBy: nil, on: lab.app.db)
            }
            let token = try await user.generateAPIKey(on: lab.app.db)
            let started = try await drain(.POST, "actions/drain", on: lab, token: token)
            let workload = try #require(started.workloads.first)
            #expect(workload.outcome == .stays)
            #expect(workload.name == nil)
            #expect(workload.projectId == nil)
            #expect(workload.reason == "You do not have permission to see why.")
            #expect(started.status == .finished)
            #expect(try await activeMoves(lab).isEmpty)
        }
    }
}
