import AppTestSupport
import Fluent
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Agent administrative revocation", .serialized, .postgresFixture)
struct AgentRevocationTests {
    @Test("The administrative state migration defaults existing rows active and reverts")
    func migrationPreservesExistingAgents() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("CREATE TABLE agents (id uuid PRIMARY KEY)").run()
            let id = UUID()
            try await sql.raw("INSERT INTO agents (id) VALUES (\(bind: id))").run()
            let migration = AddAgentAdministrativeOffline()
            try await migration.prepare(on: app.db)
            let held = try await sql.raw("SELECT administratively_offline FROM agents WHERE id = \(bind: id)")
                .first(decodingColumn: "administratively_offline", as: Bool.self)
            #expect(held == false)
            try await migration.revert(on: app.db)
            let count = try await sql.raw("SELECT count(*)::bigint AS count FROM agents")
                .first(decodingColumn: "count", as: Int64.self)
            #expect(count == 1)
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("Three heartbeat intervals cannot undo an administrative offline hold")
    func heartbeatCannotResurrect() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Hold Org")
            let agent = try await builder.createAgent(
                named: "held-node", status: .online,
                organizationScope: .organization(try org.requireID()))
            // Retain a pre-action snapshot to exercise the save race too.
            let stale = try #require(try await Agent.find(agent.id, on: app.db))
            try await Agent.query(on: app.db).filter(\.$id == agent.id!)
                .set(\.$administrativelyOffline, to: true).set(\.$status, to: .offline).update()
            stale.status = .online
            await #expect(throws: Abort.self) { try await app.agentService.saveActiveAgent(stale, on: app.db) }
            for interval in 1...3 {
                let row = try #require(try await Agent.find(agent.id, on: app.db))
                let resources = AgentResources(
                    totalCPU: 8, availableCPU: 8,
                    totalMemory: 1024, availableMemory: 1024, totalDisk: 1024, availableDisk: 1024)
                let changed = await app.agentService.applyPeriodicAgentState(
                    resources, dependencyObservations: nil, to: row,
                    at: .testing(Date().addingTimeInterval(Double(interval * 20))))
                try await app.agentService.updateAgentHeartbeat(
                    AgentHeartbeatMessage(agentId: try row.requireID().uuidString, resources: resources),
                    fromAgentKey: row.identity.key)
                #expect(try await Agent.find(row.id, on: app.db)?.status == .offline)
                #expect(!changed)
                #expect(row.status == .offline)
                await app.agentService.refreshAgentPresenceIfNeeded(agentKey: row.identity.key, force: true)
                #expect(await app.coordination.isAgentPresent(agentKey: row.identity.key) == false)
                await #expect(throws: Abort.self) {
                    try await WorkloadRegistry.requireAgentRegistration(identity: row.identity, on: app.db)
                }
            }
        }
    }

    @Test("Force-offline and resume require agent management and resume does not assert liveness")
    func resumeAuthorization() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Resume Org")
            let agent = try await builder.createAgent(
                named: "resume-node", lastHeartbeat: Date(), organizationScope: .organization(try org.requireID()))
            let admin = try await builder.createUser(
                username: "resume-admin", email: "resume-admin@example.test", isSystemAdmin: true)
            let token = try await admin.generateAPIKey(on: app.db)
            let id = try agent.requireID()
            await app.replicaBridge.recordRoute(agentKey: agent.identity.key)
            try await app.test(.POST, "/api/agents/\(id)/actions/force-offline") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            let held = try #require(try await Agent.find(id, on: app.db))
            #expect(held.administrativelyOffline)
            #expect(!held.isOnline(at: .testing(Date())))
            #expect(held.statusBasedOnHeartbeat(at: .testing(Date())) == .offline)

            let viewer = try await builder.createUser(
                username: "resume-viewer", email: "resume-viewer@example.test", isSystemAdmin: false)
            let viewerToken = try await viewer.generateAPIKey(on: app.db)
            try await app.test(.POST, "/api/agents/\(id)/actions/resume") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: viewerToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            #expect(try await Agent.find(id, on: app.db)?.administrativelyOffline == true)
            try await app.test(.POST, "/api/agents/\(id)/actions/resume") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            let resumed = try #require(try await Agent.find(id, on: app.db))
            #expect(!resumed.administrativelyOffline)
            #expect(resumed.status == .offline)
            #expect(!resumed.isOnline(at: .testing(Date())))
            #expect(resumed.statusBasedOnHeartbeat(at: .testing(Date())) == .offline)
            try await WorkloadRegistry.requireAgentRegistration(identity: resumed.identity, on: app.db)
        }
    }

    @Test("An unknown socket owner reports an unconfirmed disconnect and keeps the administrative hold on retries")
    func unknownOwnerKeepsDurableHold() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Unknown Owner Org")
            let agent = try await builder.createAgent(
                named: "unknown-owner", status: .online, lastHeartbeat: Date(),
                organizationScope: .organization(try org.requireID()))
            let admin = try await builder.createUser(
                username: "unknown-owner-admin", email: "unknown-owner@example.test", isSystemAdmin: true)
            let token = try await admin.generateAPIKey(on: app.db)
            let id = try agent.requireID()
            #expect(await app.coordination.agentRoute(agentKey: agent.identity.key) == nil)
            for _ in 0..<2 {
                try await app.test(.POST, "/api/agents/\(id)/actions/force-offline") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .accepted)
                    let body = try res.content.decode(AgentController.AgentDisconnectUnconfirmed.self)
                    #expect(!body.disconnectConfirmed)
                }
                let held = try #require(try await Agent.find(id, on: app.db))
                #expect(held.administrativelyOffline)
                #expect(held.status == .offline)
                #expect(!held.isOnline(at: .testing(Date())))
                #expect(await app.coordination.isAgentPresent(agentKey: agent.identity.key) == false)
            }
        }
    }

    @Test("Deregistration keeps the owner of each placed resource", arguments: ["vm", "sandbox", "replica", "ceph"])
    func deregistrationRequiresEvacuation(kind: String) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "evacuation")
            let project = try await builder.createProject(name: "work", description: "", organization: org)
            let agent = try await builder.createAgent(
                named: "owner", status: .offline, organizationScope: .organization(try org.requireID()))
            let id = try agent.requireID()
            let admin = try await builder.createUser(
                username: "owner-admin", email: "owner-admin@example.test", isSystemAdmin: true)
            var diskID: UUID?
            switch kind {
            case "vm":
                let vm = try await builder.createVM(name: "vm", project: project)
                vm.hypervisorId = id.uuidString
                try await vm.save(on: app.db)
            case "sandbox":
                let sandbox = try await builder.createSandbox(name: "sandbox", project: project)
                sandbox.hypervisorId = id.uuidString
                try await sandbox.save(on: app.db)
            default:
                let volume = try await builder.createVolume(name: "disk", project: project, createdBy: admin)
                if kind == "replica" {
                    diskID = try volume.requireID()
                    try await VolumeReplica(
                        volumeID: volume.requireID(), agentId: id.uuidString, state: .provisioning
                    ).create(on: app.db)
                } else {
                    volume.reconcilerAgentId = id.uuidString
                    try await volume.save(on: app.db)
                }
            }
            let token = try await admin.generateAPIKey(on: app.db)
            try await app.test(.DELETE, "/api/agents/\(id)?skipSpireDeprovision=true") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
            #expect(try await Agent.find(id, on: app.db) != nil)
            guard let diskID else { return }
            let path = "/api/volumes/\(diskID)"
            let abandon = path + "?lostAgentId=\(id)"
            // A missed heartbeat alone must never authorize data loss.
            try await app.test(.DELETE, abandon) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: {
                #expect($0.status == .conflict)
            }
            let diskAdmin = try await builder.createUser(
                username: "disk-admin", email: "disk-admin@example.test", isSystemAdmin: false)
            try await builder.addUserToOrganization(user: diskAdmin, organization: org)
            try await RoleBindingService.grant(
                principalType: .user, principalID: diskAdmin.requireID(), role: .admin,
                nodeType: .project, nodeID: project.requireID(), createdBy: admin.id, on: app.db)
            let diskToken = try await diskAdmin.generateAPIKey(on: app.db)
            try await app.test(.DELETE, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: diskToken)
            } afterResponse: {
                #expect($0.status == .accepted)
            }
            #expect(try await Volume.find(diskID, on: app.db)?.isTerminating == true)
            try await app.test(.POST, "/api/agents/\(id)/actions/force-offline") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: {
                #expect($0.status == .accepted)
            }
            // A project admin can delete the volume but cannot waive host teardown.
            try await app.test(.DELETE, abandon) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: diskToken)
            } afterResponse: {
                #expect($0.status == .forbidden)
            }
            let pending = try #require(try await Volume.find(diskID, on: app.db))
            #expect(pending.finalizers.contains(ResourceFinalizer.agentAbsent.rawValue))
            try await app.test(.DELETE, abandon) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: {
                #expect($0.status == .accepted)
            }
            await app.backgroundTasks.drain(timeout: .seconds(10))
            #expect(try await Volume.find(diskID, on: app.db) == nil)
            try await app.test(.DELETE, "/api/agents/\(id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: {
                #expect($0.status == .accepted)
            }
            #expect(try await Agent.find(id, on: app.db) == nil)
        }
    }

    @Test("Removing an agent nobody holds a socket for succeeds without claiming it disconnected")
    func removingUnreachableAgentSucceeds() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Unreachable Removal Org")
            let agent = try await builder.createAgent(
                named: "unreachable-removal", status: .offline,
                organizationScope: .organization(try org.requireID()))
            let admin = try await builder.createUser(
                username: "unreachable-removal-admin", email: "unreachable-removal@example.test",
                isSystemAdmin: true)
            let token = try await admin.generateAPIKey(on: app.db)
            let id = try agent.requireID()
            try await app.test(.DELETE, "/api/agents/\(id)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
                let body = try res.content.decode(AgentController.AgentDisconnectUnconfirmed.self)
                #expect(!body.disconnectConfirmed)
            }
            #expect(try await Agent.find(id, on: app.db) == nil)
        }
    }

    @Test("Repeated resume preserves a fresh heartbeat established after releasing the hold")
    func repeatedResumePreservesHeartbeat() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Idempotent Resume Org")
            let agent = try await builder.createAgent(
                named: "resumed-healthy", status: .offline, lastHeartbeat: Date(),
                organizationScope: .organization(try org.requireID()))
            let id = try agent.requireID()
            try await Agent.query(on: app.db).filter(\.$id == id)
                .set(\.$administrativelyOffline, to: true).update()
            let admin = try await builder.createUser(
                username: "idempotent-resume-admin", email: "idempotent-resume@example.test", isSystemAdmin: true)
            let token = try await admin.generateAPIKey(on: app.db)
            try await app.test(.POST, "/api/agents/\(id)/actions/resume") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            let released = try #require(try await Agent.find(id, on: app.db))
            #expect(!released.administrativelyOffline)
            #expect(released.lastHeartbeat == nil)
            #expect(released.status == .offline)

            let heartbeat = Date()
            try await Agent.query(on: app.db).filter(\.$id == id)
                .set(\.$lastHeartbeat, to: heartbeat).set(\.$status, to: .online).update()
            let fresh = try #require(try await Agent.find(id, on: app.db))
            for _ in 0..<2 {
                try await app.test(.POST, "/api/agents/\(id)/actions/resume") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .noContent)
                }
                let unchanged = try #require(try await Agent.find(id, on: app.db))
                #expect(unchanged.lastHeartbeat == fresh.lastHeartbeat)
                #expect(unchanged.status == .online)
                #expect(unchanged.isOnline(at: .testing(Date())))
            }
        }
    }

    @Test("Missing rows do not prevent identity-keyed claim cleanup")
    func deletedRowClaimsAreCleared() async throws {
        try await withTestApp { app in
            let identity = AgentIdentity(trustDomain: "strato.local", name: "already-deleted")
            await app.coordination.recordAgentPresence(agentKey: identity.key)
            await app.replicaBridge.recordRoute(agentKey: identity.key)
            #expect(await app.agentService.forceUnregisterAgent(identity) == .confirmed)
            #expect(await app.coordination.isAgentPresent(agentKey: identity.key) == false)
            #expect(await app.coordination.agentRoute(agentKey: identity.key) == nil)
        }
    }
}
