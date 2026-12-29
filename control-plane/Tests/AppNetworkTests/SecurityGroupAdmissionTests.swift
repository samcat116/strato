import AppTestSupport
import Fluent
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Security group admission races", .serialized, .postgresFixture)
struct SecurityGroupAdmissionTests {
    private func withFixture(
        _ body: (Application, UUID, String) async throws -> Void
    ) async throws {
        try await withTestApp(maxConnectionsPerEventLoop: 8) { app in
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(isSystemAdmin: true)
            let org = try await builder.createOrganization()
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = try org.requireID()
            try await user.save(on: app.db)
            let project = try await builder.createProject(
                name: "admission", description: "race", organization: org)
            let token = try await user.generateAPIKey(on: app.db)
            try await body(app, project.requireID(), token)
        }
    }

    /// Don't merely hope the two requests overlap. Hold the admission lock until
    /// PostgreSQL reports that both actual API handlers are waiting on it.
    private func waitForBothRequests(key: AdvisoryLockKey, on db: any Database) async throws -> Bool {
        let sql = try #require(db as? any SQLDatabase)
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while ContinuousClock.now < deadline {
            let waiting = try await sql.raw(
                """
                SELECT count(*)::int AS waiting FROM pg_locks
                WHERE locktype = 'advisory' AND NOT granted AND objsubid = 2
                  AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
                  AND classid::bigint = \(bind: Int64(key.namespace.rawValue))
                  AND objid::bigint = \(bind: Int64(UInt32(bitPattern: key.objectDigest)))
                """
            ).first(decodingColumn: "waiting", as: Int.self)
            if waiting == 2 { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func race(
        app: Application, key: AdvisoryLockKey,
        operation: @escaping @Sendable (Int) async throws -> HTTPStatus
    ) async throws -> [HTTPStatus] {
        let (tasks, reachedAdmission) = try await app.db.transaction { held in
            try await AdvisoryLock.acquireTransactionLock(key, on: held)
            let tasks = [Task { try await operation(0) }, Task { try await operation(1) }]
            // Await both task results after releasing admission, even if
            // observing the waiters fails; don't leave requests in the fixture.
            let reached = (try? await waitForBothRequests(key: key, on: app.db)) ?? false
            return (tasks, reached)
        }
        let completed = await [tasks[0].result, tasks[1].result]
        #expect(reachedAdmission, "Both handlers must wait on admission before release")
        return try completed.map { try $0.get() }
    }

    @Test("Concurrent group creates leave room for the default group", arguments: [true, false])
    func groupCap(defaultExists: Bool) async throws {
        try await withFixture { app, projectID, token in
            if defaultExists {
                _ = try await SecurityGroupService.ensureDefaultGroup(projectID: projectID, on: app.db)
            }
            // Leave one custom slot. The missing-default case checks that its
            // slot stays available even if a project predates default creation.
            for index in 0..<(SecurityGroup.maxGroupsPerProject - 2) {
                try await SecurityGroup(projectID: projectID, name: "filler-\(index)").save(on: app.db)
            }

            let statuses = try await race(app: app, key: .object(.securityGroupAdmission, id: projectID)) { index in
                var status = HTTPStatus.internalServerError
                try await app.test(.POST, "/api/security-groups") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        CreateSecurityGroupRequest(name: "contender-\(index)", projectId: projectID))
                } afterResponse: { response in
                    status = response.status
                }
                return status
            }
            #expect(statuses.filter { $0 == .ok }.count == 1)
            #expect(statuses.filter { $0 == .forbidden }.count == 1)

            // The fallback remains usable, without taking the admission lock
            // or adding new lock ordering constraints to VM-create paths.
            _ = try await SecurityGroupService.ensureDefaultGroup(projectID: projectID, on: app.db)
            #expect(
                try await SecurityGroup.query(on: app.db).filter(\.$project.$id == projectID).count()
                    == SecurityGroup.maxGroupsPerProject)
        }
    }

    @Test("Concurrent rule creates cannot exceed the group cap or advance generation twice")
    func ruleCap() async throws {
        try await withFixture { app, projectID, token in
            let group = SecurityGroup(projectID: projectID, name: "rule-race")
            try await group.save(on: app.db)
            let groupID = try group.requireID()
            let startGeneration = group.generation
            for _ in 0..<(SecurityGroup.maxRulesPerGroup - 1) {
                try await SecurityGroupRule(
                    securityGroupID: groupID, direction: .egress, ethertype: .ipv4
                ).save(on: app.db)
            }

            let statuses = try await race(app: app, key: .object(.securityGroupAdmission, id: groupID)) { _ in
                var status = HTTPStatus.internalServerError
                try await app.test(.POST, "/api/security-groups/\(groupID)/rules") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        CreateSecurityGroupRuleRequest(direction: .ingress, ethertype: .ipv4))
                } afterResponse: { response in
                    status = response.status
                }
                return status
            }
            #expect(statuses.filter { $0 == .ok }.count == 1)
            #expect(statuses.filter { $0 == .forbidden }.count == 1)
            #expect(
                try await SecurityGroupRule.query(on: app.db).filter(\.$securityGroup.$id == groupID).count()
                    == SecurityGroup.maxRulesPerGroup)
            #expect(try await SecurityGroup.find(groupID, on: app.db)?.generation == startGeneration + 1)
        }
    }
}
