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

    private func race(
        app: Application, key: AdvisoryLockKey,
        operation: @escaping @Sendable (Int) async throws -> HTTPStatus
    ) async throws -> [HTTPStatus] {
        try await admissionRace(
            app: app, key: key, first: { try await operation(0) }, second: { try await operation(1) })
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
